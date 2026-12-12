import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../../domain/sprout_garden.dart';
import '../../../domain/sprout_growth.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import '../common/glass_surface.dart';
import '../common/sprout_art.dart';
import '../common/sprout_living_stage.dart';
import 'sprout_game_chrome.dart';

enum _GreenhouseCatState {
  sleeping,
  hoppingOut,
  turning,
  walking,
  sitting,
  returning,
  hoppingIn,
}

/// 轻芽温室 V7 纯游戏化全景互动主舞台：
/// - 像素级透视对齐：雕花主工作台桌面（85%）、左右多层花架落地及每层木板精校（73%/50%/22%）与真实地面接触影
/// - 顶蔓按原画完整比例自然垂落（彻底消除水平直切截断），生态瓶与风铃真实悬垂于木质横杆
/// - 顶栏右侧采用同源雕花胡桃木黄铜托盘，与左上状态丝带浑然一体
/// - 橘猫采用 6 帧全交替四足步态（同地面基线像素级对齐）+ 动量加减速 + 坐姿自然转身 + 抛物线跃篮 + 静坐微呼吸
class SproutGameScene extends StatefulWidget {
  const SproutGameScene({
    super.key,
    required this.garden,
    required this.live,
    required this.activeSkyPhase,
    required this.skyPhaseOverride,
    required this.whisper,
    required this.isHarvestedToday,
    required this.drawingToday,
    required this.refreshing,
    required this.showBackButton,
    required this.mistTriggerTick,
    required this.breezeTriggerTick,
    required this.catPetTick,
    required this.onBack,
    required this.onRefresh,
    required this.onTapPlant,
    required this.onMistPlant,
    required this.onTriggerBreeze,
    required this.onTapCritter,
    required this.onPetCat,
    required this.onTapTeaSet,
    required this.onTapTerrarium,
    required this.onCycleSkyPhase,
    required this.onOpenGachaHall,
    required this.onOpenQuests,
    required this.onOpenShareCard,
    required this.onOpenAlmanac,
    required this.onOpenDressing,
    required this.onOpenCalendar,
    required this.onTapShelfSlot,
    required this.onOpenDirectory,
  });

  final SproutGardenSnapshot garden;
  final SproutGrowthState live;
  final GreenhouseSkyPhase activeSkyPhase;
  final GreenhouseSkyPhase? skyPhaseOverride;
  final String whisper;
  final bool isHarvestedToday;
  final bool drawingToday;
  final bool refreshing;
  final bool showBackButton;
  final int mistTriggerTick;
  final int breezeTriggerTick;
  final int catPetTick;
  final VoidCallback? onBack;
  final VoidCallback onRefresh;
  final VoidCallback onTapPlant;
  final VoidCallback onMistPlant;
  final VoidCallback onTriggerBreeze;
  final VoidCallback onTapCritter;
  final void Function(String actionHint) onPetCat;
  final VoidCallback onTapTeaSet;
  final VoidCallback onTapTerrarium;
  final VoidCallback onCycleSkyPhase;
  final VoidCallback onOpenGachaHall;
  final VoidCallback onOpenQuests;
  final VoidCallback onOpenShareCard;
  final VoidCallback onOpenAlmanac;
  final VoidCallback onOpenDressing;
  final VoidCallback onOpenCalendar;
  final ValueChanged<int> onTapShelfSlot;
  final VoidCallback onOpenDirectory;

  @override
  State<SproutGameScene> createState() => _SproutGameSceneState();
}

class _SproutGameSceneState extends State<SproutGameScene>
    with TickerProviderStateMixin {
  late final AnimationController _ambientCtrl;
  late final AnimationController _breezeCtrl;
  late final AnimationController _mistCtrl;
  late final AnimationController _plantTapCtrl;
  late final AnimationController _catPurrCtrl;
  late final AnimationController _critterCtrl;

  // 温室橘猫 6 帧全交替四足物理巡游状态机
  static const double _kCatHomeNormX = 0.785;
  static const List<SproutSceneDecor> _kWalkFrames = [
    SproutSceneDecor.catWalk1,
    SproutSceneDecor.catWalk2,
    SproutSceneDecor.catWalk3,
    SproutSceneDecor.catWalk4,
    SproutSceneDecor.catWalk5,
    SproutSceneDecor.catWalk6,
  ];
  final math.Random _catRng = math.Random();
  Ticker? _catTicker;
  Duration _catLastElapsed = Duration.zero;
  _GreenhouseCatState _catState = _GreenhouseCatState.sleeping;
  _GreenhouseCatState _catPostTurnState = _GreenhouseCatState.walking;
  double _catNormX = _kCatHomeNormX;
  double _catTargetNormX = _kCatHomeNormX;
  double _catVelX = 0.0;
  double _catStrideDist = 0.0;
  double _catHopT = 0.0;
  bool _catFacingRight = false;
  bool _catPendingRight = false;
  double _catStateTimer = 0.0;
  int _catWaypointsLeft = 0;
  bool _catFramesPrecached = false;

  @override
  void initState() {
    super.initState();
    _ambientCtrl = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 14),
    );
    _breezeCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1450),
    );
    _mistCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    );
    _plantTapCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 780),
    );
    _catPurrCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1150),
    );
    _critterCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_catFramesPrecached) {
      _catFramesPrecached = true;
      for (final d in const [
        SproutSceneDecor.catBasketEmpty,
        SproutSceneDecor.catWalk1,
        SproutSceneDecor.catWalk2,
        SproutSceneDecor.catWalk3,
        SproutSceneDecor.catWalk4,
        SproutSceneDecor.catWalk5,
        SproutSceneDecor.catWalk6,
        SproutSceneDecor.catSit,
      ]) {
        precacheImage(AssetImage(d.assetPath), context);
      }
    }
    _syncAmbient();
  }

  @override
  void didUpdateWidget(covariant SproutGameScene oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.live.mood != widget.live.mood) {
      _syncAmbient();
    }
    final reduced = QingyaMotion.isReducedNow(context);
    if (oldWidget.mistTriggerTick != widget.mistTriggerTick &&
        widget.mistTriggerTick > 0 &&
        !reduced) {
      unawaited(_mistCtrl.forward(from: 0));
    }
    if (oldWidget.breezeTriggerTick != widget.breezeTriggerTick &&
        widget.breezeTriggerTick > 0 &&
        !reduced) {
      unawaited(_breezeCtrl.forward(from: 0));
    }
    if (oldWidget.catPetTick != widget.catPetTick &&
        widget.catPetTick > 0 &&
        !reduced) {
      unawaited(_catPurrCtrl.forward(from: 0));
    }
  }

  void _syncAmbient() {
    final reduced = QingyaMotion.isReduced(context);
    final visible = ShellBranchScope.isVisibleOf(context);
    final tickerEnabled = TickerMode.valuesOf(context).enabled;
    final wantsRun = !reduced &&
        visible &&
        tickerEnabled &&
        widget.live.mood != SproutMood.offline;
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

  void _ensureCatTickerRunning() {
    if (_catTicker != null) return;
    _catLastElapsed = Duration.zero;
    _catTicker = createTicker(_onCatTick)..start();
  }

  void _stopCatTicker() {
    _catTicker?.stop();
    _catTicker?.dispose();
    _catTicker = null;
    _catLastElapsed = Duration.zero;
  }

  double _pickNextCatWaypoint(double current) {
    const candidates = [0.22, 0.34, 0.48, 0.62, 0.70];
    final far = [
      for (final x in candidates)
        if ((x - current).abs() >= 0.14) x,
    ];
    final pool = far.isNotEmpty ? far : candidates;
    return pool[_catRng.nextInt(pool.length)];
  }

  /// 当行进方向改变时，经由正面坐姿自然转身（避免平面纸片式横向压扁）。
  void _beginTurnOrMove({
    required bool wantRight,
    required _GreenhouseCatState nextState,
    bool forceSkipTurn = false,
  }) {
    if (forceSkipTurn ||
        _catFacingRight == wantRight ||
        _catState == _GreenhouseCatState.sitting) {
      _catFacingRight = wantRight;
      _catPendingRight = wantRight;
      _catState = nextState;
    } else {
      _catPendingRight = wantRight;
      _catPostTurnState = nextState;
      _catVelX = 0.0;
      _catStateTimer = 0.20;
      _catState = _GreenhouseCatState.turning;
    }
  }

  void _onCatTick(Duration elapsed) {
    if (!mounted) return;
    if (_catLastElapsed == Duration.zero) {
      _catLastElapsed = elapsed;
      return;
    }
    final dt =
        ((elapsed - _catLastElapsed).inMicroseconds / 1e6).clamp(0.0, 0.05);
    _catLastElapsed = elapsed;
    if (dt <= 0) return;

    const maxSpeed = 0.082;
    const accel = 0.24;

    setState(() {
      switch (_catState) {
        case _GreenhouseCatState.sleeping:
          _catVelX = 0;
          _stopCatTicker();
          break;

        case _GreenhouseCatState.hoppingOut:
          _catHopT += dt / 0.40;
          _catNormX = _kCatHomeNormX -
              0.058 * Curves.easeOutCubic.transform(_catHopT.clamp(0.0, 1.0));
          if (_catHopT >= 1.0) {
            _catHopT = 0.0;
            _catFacingRight = false;
            _catState = _GreenhouseCatState.walking;
          }
          break;

        case _GreenhouseCatState.turning:
          _catVelX = 0.0;
          _catStateTimer -= dt;
          if (_catStateTimer <= 0) {
            _catFacingRight = _catPendingRight;
            _catState = _catPostTurnState;
          }
          break;

        case _GreenhouseCatState.walking:
        case _GreenhouseCatState.returning:
          final goal = _catState == _GreenhouseCatState.returning
              ? (_kCatHomeNormX - 0.058)
              : _catTargetNormX;
          final diff = goal - _catNormX;
          final absDiff = diff.abs();
          if (absDiff > 0.008) {
            final needRight = diff > 0;
            if (needRight != _catFacingRight) {
              _beginTurnOrMove(wantRight: needRight, nextState: _catState);
              break;
            }
          }
          // 临近目标平滑减速（真实脚感阻尼）
          final desiredSpeed =
              math.min(maxSpeed, (absDiff * 2.4).clamp(0.016, maxSpeed));
          final desiredVel = diff.sign * desiredSpeed;
          final deltaVel = desiredVel - _catVelX;
          final maxDelta = accel * dt;
          _catVelX += deltaVel.clamp(-maxDelta, maxDelta);

          final stepX = _catVelX * dt;
          if (absDiff <= stepX.abs() + 0.003) {
            _catNormX = goal;
            _catVelX = 0.0;
            if (_catState == _GreenhouseCatState.returning) {
              _catHopT = 0.0;
              _beginTurnOrMove(
                wantRight: true,
                nextState: _GreenhouseCatState.hoppingIn,
              );
            } else {
              _catState = _GreenhouseCatState.sitting;
              _catStateTimer = 2.6 + _catRng.nextDouble() * 1.4;
            }
          } else {
            _catNormX += stepX;
            // 6 帧步态严格绑定真实位移距离（每满周期 ≈ 1 倍身长，零脚滑！）
            _catStrideDist += stepX.abs();
          }
          break;

        case _GreenhouseCatState.sitting:
          _catVelX = 0.0;
          _catStateTimer -= dt;
          if (_catStateTimer <= 0) {
            if (_catWaypointsLeft > 0) {
              _catWaypointsLeft--;
              _catTargetNormX = _pickNextCatWaypoint(_catNormX);
              _beginTurnOrMove(
                wantRight: _catTargetNormX > _catNormX,
                nextState: _GreenhouseCatState.walking,
                forceSkipTurn: true,
              );
            } else {
              _beginTurnOrMove(
                wantRight: (_kCatHomeNormX - 0.058) > _catNormX,
                nextState: _GreenhouseCatState.returning,
                forceSkipTurn: true,
              );
            }
          }
          break;

        case _GreenhouseCatState.hoppingIn:
          _catHopT += dt / 0.40;
          _catNormX = (_kCatHomeNormX - 0.058) +
              0.058 * Curves.easeInOutCubic.transform(_catHopT.clamp(0.0, 1.0));
          if (_catHopT >= 1.0) {
            _catHopT = 0.0;
            _catNormX = _kCatHomeNormX;
            _catState = _GreenhouseCatState.sleeping;
            _stopCatTicker();
          }
          break;
      }
    });
  }

  void _handleTapCat() {
    final reduced = QingyaMotion.isReducedNow(context);
    if (!reduced) {
      unawaited(_catPurrCtrl.forward(from: 0));
    }

    if (reduced) {
      setState(() {
        if (_catState == _GreenhouseCatState.sleeping) {
          _catState = _GreenhouseCatState.sitting;
          _catNormX = 0.62;
          _catFacingRight = false;
        } else {
          _catState = _GreenhouseCatState.sleeping;
          _catNormX = _kCatHomeNormX;
        }
      });
      widget.onPetCat(
        _catState == _GreenhouseCatState.sitting
            ? '橘猫伸了个懒腰跳出藤篮，蹲在花台前眯眼朝你打招呼。'
            : '橘猫轻轻跃回暖阳藤篮，蜷成一团安稳打起盹来。',
      );
      return;
    }

    setState(() {
      switch (_catState) {
        case _GreenhouseCatState.sleeping:
          _catNormX = _kCatHomeNormX;
          _catTargetNormX = _pickNextCatWaypoint(_kCatHomeNormX - 0.06);
          _catFacingRight = false;
          _catPendingRight = false;
          _catWaypointsLeft = 2;
          _catStrideDist = 0;
          _catVelX = 0;
          _catHopT = 0;
          _catState = _GreenhouseCatState.hoppingOut;
          _ensureCatTickerRunning();
          widget.onPetCat('橘猫轻盈跃出藤篮，晃着尾巴在石板地上慢慢踱步。');
          break;
        case _GreenhouseCatState.hoppingOut:
        case _GreenhouseCatState.turning:
        case _GreenhouseCatState.walking:
        case _GreenhouseCatState.returning:
        case _GreenhouseCatState.hoppingIn:
          _catVelX = 0;
          _catHopT = 0;
          _catState = _GreenhouseCatState.sitting;
          _catStateTimer = 3.0;
          widget.onPetCat('橘猫停下脚步端坐起来，眯着眼睛发出轻柔呼噜声。');
          break;
        case _GreenhouseCatState.sitting:
          _catTargetNormX = _pickNextCatWaypoint(_catNormX);
          _catWaypointsLeft = math.max(_catWaypointsLeft, 1);
          _beginTurnOrMove(
            wantRight: _catTargetNormX > _catNormX,
            nextState: _GreenhouseCatState.walking,
            forceSkipTurn: true,
          );
          _ensureCatTickerRunning();
          widget.onPetCat('小猫蹭了蹭你的掌心，又迈开轻快的小步子巡游去了。');
          break;
      }
    });
  }

  void _handleTapEmptyBasket() {
    if (_catState == _GreenhouseCatState.sleeping) return;
    final reduced = QingyaMotion.isReducedNow(context);
    if (reduced) {
      setState(() {
        _catState = _GreenhouseCatState.sleeping;
        _catNormX = _kCatHomeNormX;
      });
    } else {
      setState(() {
        final goal = _kCatHomeNormX - 0.058;
        _beginTurnOrMove(
          wantRight: goal >= _catNormX,
          nextState: _GreenhouseCatState.returning,
        );
        _ensureCatTickerRunning();
      });
    }
    widget.onPetCat('轻轻拍了拍暖阳藤篮，橘猫迈着小碎步回来准备小憩。');
  }

  @override
  void dispose() {
    _stopCatTicker();
    _ambientCtrl.dispose();
    _breezeCtrl.dispose();
    _mistCtrl.dispose();
    _plantTapCtrl.dispose();
    _catPurrCtrl.dispose();
    _critterCtrl.dispose();
    super.dispose();
  }

  SproutSceneBackdrop _backdropFor(GreenhouseSkyPhase phase) => switch (phase) {
        GreenhouseSkyPhase.morning => SproutSceneBackdrop.morning,
        GreenhouseSkyPhase.day => SproutSceneBackdrop.day,
        GreenhouseSkyPhase.dusk => SproutSceneBackdrop.dusk,
        GreenhouseSkyPhase.night => SproutSceneBackdrop.night,
      };

  SproutCritterKind _resolveCritter(GreenhouseSkyPhase phase) {
    final variety = widget.live.variety;
    if (phase == GreenhouseSkyPhase.night ||
        variety == SproutVariety.moonlight ||
        variety == SproutVariety.aurora ||
        variety == SproutVariety.cnWintersweet ||
        variety == SproutVariety.cnQionghua) {
      return SproutCritterKind.firefly;
    }
    if (widget.live.stage == SproutStage.seed ||
        widget.live.stage == SproutStage.germinate ||
        widget.garden.profile.equippedPot == SproutPot.mossStone) {
      return SproutCritterKind.ladybug;
    }
    return switch (variety) {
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
      _ => SproutCritterKind.butterfly,
    };
  }

  String _skyShortLabel() => switch (widget.skyPhaseOverride) {
        null => '天光',
        GreenhouseSkyPhase.morning => '晨光',
        GreenhouseSkyPhase.day => '晴昼',
        GreenhouseSkyPhase.dusk => '暮霞',
        GreenhouseSkyPhase.night => '静夜',
      };

  @override
  Widget build(BuildContext context) {
    final garden = widget.garden;
    final live = widget.live;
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
        .clamp(math.min(drawsUsed, maxDraws), maxDraws)
        .toInt();
    final availableDraws = lottery.availableDraws;
    final claimableQuests = garden.claimableQuestCount;
    final canDrawNow = availableDraws > 0;
    final isNight = widget.activeSkyPhase == GreenhouseSkyPhase.night;
    final isDusk = widget.activeSkyPhase == GreenhouseSkyPhase.dusk;
    final backdrop = _backdropFor(widget.activeSkyPhase);
    final critter = _resolveCritter(widget.activeSkyPhase);
    final heroTitle = (drawnToday && drawnVariety != null)
        ? drawnVariety.labelZh
        : (canDrawNow ? '花种就绪 · 可祈愿' : live.displayTitle);

    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        final h = constraints.maxHeight;
        final compact = w < 720 || (w < 860 && h > w * 1.15);
        final wide = w >= 980;
        final topPad = MediaQuery.paddingOf(context).top;
        final bottomPad = MediaQuery.paddingOf(context).bottom;
        final topHudY = topPad + (compact ? 6.0 : 12.0);
        final topHudH = compact ? 44.0 : 56.0;
        final dockH = (compact ? 72.0 : 84.0) + bottomPad;

        // 顶蔓按 1286x511 原画自然宽高完整渲染（手机端下移避让顶栏，零遮挡截断）
        final vineW = w;
        final vineH = compact
            ? (vineW / 2.517).clamp(108.0, 154.0)
            : (vineW / 2.517).clamp(130.0, h * 0.48);
        final vineTop = compact
            ? topHudY + topHudH - 14.0
            : topHudY + topHudH * 0.25 - vineH * 0.145;
        // 木质横杆在原画 15.5% 处，吊挂生态瓶与风铃精准挂在横杆下方
        final rodY = vineTop + vineH * 0.155;

        // 手机竖屏顶部悬挂木花架区域（紧贴顶蔓下方，容纳全部 5 盆陈列花，绝不浮空挡主花！）
        final compactWallShelfTop = topHudY + topHudH + 22.0;
        final compactWallShelfH = 98.0;
        final compactWallShelfBottomY = compactWallShelfTop + compactWallShelfH;

        // 雕花木艺主工作台（1407x753 -> 1.869），实测桌台面在图高 85% 处
        final maxTableH =
            (h - topHudY - topHudH - dockH) * (compact ? 0.30 : 0.41);
        final tableW = (compact
                ? (w * 0.90).clamp(272.0, 396.0)
                : (wide
                    ? (w * 0.38).clamp(430.0, 620.0)
                    : (w * 0.50).clamp(340.0, 460.0)))
            .clamp(250.0, maxTableH * 1.869);
        final tableH = tableW / 1.869;
        final tableBottom = dockH + (compact ? 14.0 : 24.0);
        final tableSurfaceBottom = tableBottom + tableH * 0.85;

        final rugW = (tableW * 1.24).clamp(284.0, w - 12);
        final rugH = rugW / 3.25;
        final rugBottom = dockH + (compact ? 4.0 : 6.0);

        // 宽屏左右多层侧花架透视放大精校（手机竖屏改用上方挂墙木花架，不再硬塞两座落地架）
        final availVertical =
            (h - topHudY - topHudH - dockH).clamp(260.0, 920.0);
        final sideShelfInset = compact ? 4.0 : (w * 0.036).clamp(14.0, 74.0);
        final sideLaneW = compact
            ? w * 0.34
            : ((w - tableW) * 0.5 - sideShelfInset - 18.0).clamp(148.0, 390.0);
        final maxShelfHByWidth = sideLaneW / (640.0 / 917.0);
        final sideShelfH = compact
            ? 0.0
            : math.min(
                (availVertical * 0.72).clamp(265.0, 540.0),
                maxShelfHByWidth.clamp(250.0, 540.0),
              );
        final leftShelfW = sideShelfH * (503.0 / 920.0);
        final rightShelfW = sideShelfH * (640.0 / 917.0);
        final sideShelfBottom = (dockH * 0.56).clamp(34.0, 56.0);

        // 中央主盆栽（底座稳踩大理石木桌面，手机端预留充足上空给花语气泡与挂墙花架）
        final availAboveTable = compact
            ? (h - tableSurfaceBottom - compactWallShelfBottomY)
                .clamp(130.0, 460.0)
            : (h - tableSurfaceBottom - topHudY - topHudH).clamp(160.0, 620.0);
        final heroSize = compact
            ? (availAboveTable * 0.54).clamp(124.0, 192.0)
            : (availAboveTable * 0.60).clamp(136.0, wide ? 248.0 : 198.0);

        final propSize = compact ? 48.0 : (wide ? 70.0 : 58.0);
        final basketCatSize = compact ? 66.0 : (wide ? 104.0 : 82.0);
        final walkingCatSize = compact ? 66.0 : (wide ? 104.0 : 82.0);

        // 藤篮安放于右前地面（主工作台与右侧花架之间的石板空位，彻底避开右架桌腿！）
        final basketMinX = w * 0.5 + tableW * 0.5 + basketCatSize * 0.28;
        final basketMaxX = math.max(
          basketMinX,
          w - rightShelfW - sideShelfInset - basketCatSize * 0.24,
        );
        final basketCenterX = compact
            ? w - basketCatSize * 0.54
            : ((w * 0.5 + tableW * 0.5 + (w - rightShelfW - sideShelfInset)) *
                    0.5)
                .clamp(basketMinX, basketMaxX);
        final basketBottom = dockH + (compact ? 2.0 : 4.0);

        // 橘猫物理位置与跳篮弧线 / 6 帧步态微起伏 / 坐姿呼吸动效计算
        final isMoving = _catState == _GreenhouseCatState.walking ||
            _catState == _GreenhouseCatState.returning;
        final isHopping = _catState == _GreenhouseCatState.hoppingOut ||
            _catState == _GreenhouseCatState.hoppingIn;
        final isFrontPose = _catState == _GreenhouseCatState.sitting ||
            _catState == _GreenhouseCatState.turning;
        final liveCatCenterX = _catState == _GreenhouseCatState.sleeping
            ? basketCenterX
            : (_catNormX * w).clamp(
                walkingCatSize * 0.55,
                w - walkingCatSize * 0.55,
              );
        // 橘猫在最前景石板通道行走，绝不穿过桌子下层木板或遮挡木牌
        final hopArcY = isHopping
            ? math.sin(_catHopT.clamp(0.0, 1.0) * math.pi) * 26.0
            : 0.0;
        final stepPhase = _catStrideDist * 82.0 * (math.pi / 3.0);
        final walkBob = isMoving ? (math.sin(stepPhase).abs() * 1.6) : 0.0;
        final walkTilt = isMoving
            ? math.sin(stepPhase) * 0.015 * (_catFacingRight ? 1 : -1)
            : (isHopping
                ? math.cos(_catHopT.clamp(0.0, 1.0) * math.pi) *
                    0.13 *
                    (_catFacingRight ? -1 : 1)
                : 0.0);
        final squashY = isMoving
            ? 1.0 + math.sin(stepPhase).abs() * 0.014
            : (isHopping
                ? 1.0 + math.sin(_catHopT.clamp(0.0, 1.0) * math.pi) * 0.045
                : 1.0);
        final stretchX = 2.0 - squashY;
        final frameIdx = isHopping
            ? (_catHopT < 0.5 ? 0 : 2)
            : (_catStrideDist * 82.0).floor() % _kWalkFrames.length;
        final liveCatBottom = _catState == _GreenhouseCatState.sleeping
            ? basketBottom
            : dockH - (compact ? 6.0 : 4.0);

        final showcaseEntries = garden.resolvedShowcaseEntries;
        final leftShelfEntries = showcaseEntries.take(3).toList();
        final rightShelfEntries = showcaseEntries.skip(3).take(2).toList();
        final reduced = QingyaMotion.isReduced(context);

        return ClipRect(
          child: Stack(
            fit: StackFit.expand,
            children: [
              // 第 0 层：四时段 2.4K 高清像素对齐手绘温室全景背景
              Positioned.fill(
                child: AnimatedSwitcher(
                  duration: QingyaMotion.duration(
                    context,
                    const Duration(milliseconds: 650),
                  ),
                  child: SizedBox.expand(
                    key: ValueKey(backdrop),
                    child: Image.asset(
                      backdrop.assetPath,
                      fit: BoxFit.cover,
                      alignment: Alignment.center,
                      isAntiAlias: true,
                      filterQuality: FilterQuality.high,
                      errorBuilder: (_, __, ___) => const ColoredBox(
                        color: Color(0xFFE9DEC9),
                      ),
                    ),
                  ),
                ),
              ),

              // 第 0.5 层：玻璃穹顶与窗外动态背景层（闪烁星穹、流星、流动云霭、斜射丁达尔光束、远景粉蝶）
              if (!reduced)
                Positioned.fill(
                  child: IgnorePointer(
                    child: AnimatedBuilder(
                      animation: Listenable.merge([_ambientCtrl, _breezeCtrl]),
                      builder: (context, _) => CustomPaint(
                        painter: _GreenhouseSkyMotionPainter(
                          skyPhase: widget.activeSkyPhase,
                          ambientT: _ambientCtrl.value,
                          breezeT: _breezeCtrl.value,
                        ),
                      ),
                    ),
                  ),
                ),

              // 第 1 层：前景环境氛围层（黄铜灯摇曳暖晕、飘舞手绘花瓣/流萤光点、喷雾细滴与橘猫飘心）
              Positioned.fill(
                child: IgnorePointer(
                  child: AnimatedBuilder(
                    animation: Listenable.merge([
                      _ambientCtrl,
                      _breezeCtrl,
                      _mistCtrl,
                      _catPurrCtrl,
                    ]),
                    builder: (context, _) => CustomPaint(
                      painter: _GreenhouseGameAtmospherePainter(
                        skyPhase: widget.activeSkyPhase,
                        variety: live.variety,
                        ambientT: _ambientCtrl.value,
                        breezeT: _breezeCtrl.value,
                        mistT: _mistCtrl.value,
                        catPurrT: _catPurrCtrl.value,
                        heroCenter: Offset(
                          w * 0.5,
                          h - tableSurfaceBottom - heroSize * 0.44,
                        ),
                        catCenter: Offset(
                          liveCatCenterX,
                          h - liveCatBottom - hopArcY - walkingCatSize * 0.65,
                        ),
                        lanternCenter: Offset(
                          w * 0.5 + tableW * (w >= 720 ? 0.39 : 0.34),
                          h - tableSurfaceBottom - propSize * 0.45,
                        ),
                      ),
                    ),
                  ),
                ),
              ),

              // 第 2 层：顶部前景垂挂常春藤（完整原画比例，零水平直切截断！）
              Positioned(
                top: vineTop,
                left: 0,
                right: 0,
                height: vineH,
                child: IgnorePointer(
                  child: AnimatedBuilder(
                    animation: Listenable.merge([_ambientCtrl, _breezeCtrl]),
                    builder: (context, child) {
                      final sway = reduced
                          ? 0.0
                          : math.sin(_ambientCtrl.value * 2 * math.pi) * 0.006 +
                              (_breezeCtrl.value > 0 && _breezeCtrl.value < 1
                                  ? math.sin(_breezeCtrl.value * 5 * math.pi) *
                                      (1 - _breezeCtrl.value) *
                                      0.022
                                  : 0.0);
                      return Transform.rotate(
                        angle: sway,
                        alignment: Alignment.topCenter,
                        child: child,
                      );
                    },
                    child: Image.asset(
                      SproutSceneFurniture.hangingVines.assetPath,
                      fit: BoxFit.fitWidth,
                      alignment: Alignment.topCenter,
                      isAntiAlias: true,
                      filterQuality: FilterQuality.high,
                      errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                    ),
                  ),
                ),
              ),

              // 第 2.5 层：生态瓶与风铃真实悬垂于横杆下方（与木杆高度严格对齐）
              if (!compact)
                Positioned(
                  left: (w * 0.145).clamp(72.0, 210.0),
                  top: rodY - 4,
                  child: AnimatedBuilder(
                    animation: Listenable.merge([_ambientCtrl, _breezeCtrl]),
                    builder: (context, child) {
                      final sway = reduced
                          ? 0.0
                          : math.sin(_ambientCtrl.value * 2 * math.pi + 0.8) *
                                  0.024 +
                              (_breezeCtrl.value > 0 && _breezeCtrl.value < 1
                                  ? math.sin(_breezeCtrl.value * 6 * math.pi) *
                                      (1 - _breezeCtrl.value) *
                                      0.12
                                  : 0.0);
                      return Transform.rotate(
                        angle: sway,
                        alignment: Alignment.topCenter,
                        child: child,
                      );
                    },
                    child: SproutScenePropHotspot(
                      tooltip: '轻触玻璃微景观生态瓶',
                      onTap: widget.onTapTerrarium,
                      child: QingyaDecorArt(
                        decor: SproutSceneDecor.hangingTerrarium,
                        height: wide ? 124 : 96,
                      ),
                    ),
                  ),
                ),
              Positioned(
                right: compact ? 8.0 : (w * 0.145).clamp(72.0, 210.0),
                top: rodY - 2,
                child: AnimatedBuilder(
                  animation: Listenable.merge([_ambientCtrl, _breezeCtrl]),
                  builder: (context, child) {
                    final sway = reduced
                        ? 0.0
                        : math.sin(_ambientCtrl.value * 2 * math.pi + 2.1) *
                                0.028 +
                            (_breezeCtrl.value > 0 && _breezeCtrl.value < 1
                                ? math.sin(_breezeCtrl.value * 7 * math.pi) *
                                    (1 - _breezeCtrl.value) *
                                    0.18
                                : 0.0);
                    return Transform.rotate(
                      angle: sway,
                      alignment: Alignment.topCenter,
                      child: child,
                    );
                  },
                  child: SproutScenePropHotspot(
                    tooltip: '轻触风铃唤起穿堂微风',
                    label: compact ? null : '微风',
                    glowColor: SproutGameColors.brassHighlight,
                    onTap: widget.onTriggerBreeze,
                    child: QingyaPropArt(
                      prop: SproutPropKind.windChime,
                      size: compact ? 42 : (wide ? 76 : 60),
                    ),
                  ),
                ),
              ),

              // 第 3 层：宽屏展示左右落地多层花架；手机竖屏展示顶部挂墙手绘长木花架（容纳 5 盆陈列花，零遮挡）
              if (compact)
                Positioned(
                  left: 10,
                  right: 10,
                  top: compactWallShelfTop,
                  height: compactWallShelfH,
                  child: _CompactWallDisplayShelf(
                    entries: showcaseEntries,
                    hasAnyBlooms: garden.allBloomCandidates.isNotEmpty,
                    breezeCtrl: _breezeCtrl,
                    ambientCtrl: _ambientCtrl,
                    onTapSlot: widget.onTapShelfSlot,
                  ),
                )
              else ...[
                Positioned(
                  left: sideShelfInset,
                  bottom: sideShelfBottom,
                  width: leftShelfW,
                  height: sideShelfH,
                  child: _SideMultiTierShelf(
                    assetPath: SproutSceneFurniture.sideShelfLeft.assetPath,
                    entries: leftShelfEntries,
                    slotStartIndex: 0,
                    tierPlacements: const [
                      (0.46, 0.73),
                      (0.48, 0.50),
                      (0.50, 0.22),
                    ],
                    compact: false,
                    hasAnyBlooms: garden.allBloomCandidates.isNotEmpty,
                    breezeCtrl: _breezeCtrl,
                    ambientCtrl: _ambientCtrl,
                    onTapSlot: widget.onTapShelfSlot,
                  ),
                ),
                Positioned(
                  right: sideShelfInset,
                  bottom: sideShelfBottom,
                  width: rightShelfW,
                  height: sideShelfH,
                  child: _SideMultiTierShelf(
                    assetPath: SproutSceneFurniture.sideShelfRight.assetPath,
                    entries: rightShelfEntries,
                    slotStartIndex: 3,
                    tierPlacements: const [
                      (0.61, 0.73),
                      (0.57, 0.50),
                    ],
                    compact: false,
                    hasAnyBlooms: garden.allBloomCandidates.isNotEmpty,
                    breezeCtrl: _breezeCtrl,
                    ambientCtrl: _ambientCtrl,
                    showManageTag: true,
                    isCustomized: garden.profile.showcaseSlots.isNotEmpty,
                    onTapSlot: widget.onTapShelfSlot,
                  ),
                ),
              ],

              // 第 4 层：花台下手织暖色圆地毯 + 桌脚落地接触影
              Positioned(
                bottom: rugBottom,
                left: (w - rugW) / 2,
                width: rugW,
                height: rugH,
                child: IgnorePointer(
                  child: Image.asset(
                    SproutSceneDecor.wovenRug.assetPath,
                    fit: BoxFit.contain,
                    filterQuality: FilterQuality.medium,
                    errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                  ),
                ),
              ),
              Positioned(
                bottom: tableBottom - 4,
                left: (w - tableW * 0.92) / 2,
                width: tableW * 0.92,
                height: 16,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(999),
                      boxShadow: [
                        BoxShadow(
                          color: const Color(0xFF21140B)
                              .withValues(alpha: isNight ? 0.44 : 0.26),
                          blurRadius: 16,
                          spreadRadius: 2,
                        ),
                      ],
                    ),
                  ),
                ),
              ),

              // 第 5 层：中央雕花木艺园艺工作台
              Positioned(
                bottom: tableBottom,
                left: (w - tableW) / 2,
                width: tableW,
                height: tableH,
                child: IgnorePointer(
                  child: Image.asset(
                    SproutSceneFurniture.pottingTable.assetPath,
                    fit: BoxFit.contain,
                    isAntiAlias: true,
                    filterQuality: FilterQuality.high,
                    errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                  ),
                ),
              ),

              // 第 6 层：工作台桌面互动道具群（全部稳踩 85% 桌面基线！）
              if (w >= 720)
                Positioned(
                  left: w * 0.5 - tableW * 0.41,
                  bottom: tableSurfaceBottom - 2,
                  child: SproutScenePropHotspot(
                    tooltip: '品一口花房青瓷花茶',
                    onTap: widget.onTapTeaSet,
                    child: QingyaDecorArt(
                      decor: SproutSceneDecor.teaSet,
                      width: wide ? 60 : 48,
                      height: wide ? 60 : 48,
                    ),
                  ),
                ),

              Positioned(
                left: w * 0.5 - tableW * (w >= 720 ? 0.28 : 0.39),
                bottom: tableSurfaceBottom - 2,
                child: SproutScenePropHotspot(
                  tooltip: '轻喷水雾照料',
                  label: compact ? null : '喷雾',
                  glowColor: const Color(0xFF93E2D5),
                  onTap: widget.onMistPlant,
                  child: QingyaPropArt(
                    prop: SproutPropKind.wateringCan,
                    size: propSize,
                  ),
                ),
              ),

              Positioned(
                right: w * 0.5 - tableW * (w >= 720 ? 0.28 : 0.39),
                bottom: tableSurfaceBottom - 2,
                child: SproutScenePropHotspot(
                  tooltip: '前往祈愿花亭（余 $availableDraws 抽）',
                  label: canDrawNow ? '祈愿' : (compact ? null : '花种罐'),
                  badgeText: canDrawNow ? '$availableDraws' : null,
                  glowColor: const Color(0xFFF6C85F),
                  pulseGlow: canDrawNow,
                  highlighted: canDrawNow,
                  onTap: widget.drawingToday ? null : widget.onOpenGachaHall,
                  child: QingyaPropArt(
                    prop: SproutPropKind.seedJar,
                    size: propSize,
                  ),
                ),
              ),

              if (w >= 720)
                Positioned(
                  right: w * 0.5 - tableW * 0.41,
                  bottom: tableSurfaceBottom - 2,
                  child: SproutScenePropHotspot(
                    tooltip: '切换温室天光',
                    glowColor: const Color(0xFFFFCA68),
                    pulseGlow: isNight || isDusk,
                    onTap: widget.onCycleSkyPhase,
                    child: QingyaPropArt(
                      prop: SproutPropKind.brassLantern,
                      size: wide ? 60 : 48,
                    ),
                  ),
                ),

              // 第 7 层：主花台正中央 — 活物盆栽 + 访客小生灵 + 荣誉徽章
              Positioned(
                left: (w - heroSize) / 2,
                bottom: tableSurfaceBottom - heroSize * 0.055,
                width: heroSize,
                height: heroSize,
                child: Stack(
                  clipBehavior: Clip.none,
                  alignment: Alignment.bottomCenter,
                  children: [
                    Positioned(
                      bottom: heroSize * 0.04,
                      child: Container(
                        width: heroSize * 0.44,
                        height: 11,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(999),
                          boxShadow: [
                            BoxShadow(
                              color: const Color(0xFF2B1C10)
                                  .withValues(alpha: isNight ? 0.45 : 0.28),
                              blurRadius: 12,
                              spreadRadius: 2,
                            ),
                          ],
                        ),
                      ),
                    ),
                    AnimatedBuilder(
                      animation: Listenable.merge([
                        _ambientCtrl,
                        _breezeCtrl,
                        _plantTapCtrl,
                      ]),
                      builder: (context, child) {
                        final ambientSway = reduced
                            ? 0.0
                            : math.sin(_ambientCtrl.value * 2 * math.pi) *
                                0.015;
                        final breezeSway =
                            _breezeCtrl.value > 0 && _breezeCtrl.value < 1
                                ? math.sin(_breezeCtrl.value * 5 * math.pi) *
                                    (1 - _breezeCtrl.value) *
                                    0.075
                                : 0.0;
                        final tapBounce =
                            _plantTapCtrl.value > 0 && _plantTapCtrl.value < 1
                                ? 1.0 +
                                    math.sin(_plantTapCtrl.value * 2 * math.pi) *
                                        (1 - _plantTapCtrl.value) *
                                        0.08
                                : 1.0;
                        return Transform.rotate(
                          angle: ambientSway + breezeSway,
                          alignment: const Alignment(0, 0.72),
                          child: Transform.scale(
                            scale: tapBounce,
                            alignment: Alignment.bottomCenter,
                            child: child,
                          ),
                        );
                      },
                      child: GestureDetector(
                        behavior: HitTestBehavior.translucent,
                        onTap: () {
                          if (!reduced) {
                            unawaited(_plantTapCtrl.forward(from: 0));
                          }
                          widget.onTapPlant();
                        },
                        child: QingyaPottedSprout(
                          stage: live.stage,
                          variety: live.variety,
                          pot: garden.profile.equippedPot,
                          mood: live.mood,
                          size: heroSize,
                          animate: !reduced,
                          animatePotSwap: !reduced,
                        ),
                      ),
                    ),
                    Positioned(
                      right: heroSize * 0.02,
                      top: heroSize * 0.14,
                      child: AnimatedBuilder(
                        animation:
                            Listenable.merge([_ambientCtrl, _critterCtrl]),
                        builder: (context, child) {
                          final dx = reduced
                              ? 0.0
                              : math.cos(_ambientCtrl.value * 2 * math.pi) *
                                  7.0;
                          final dy = reduced
                              ? 0.0
                              : math.sin(_ambientCtrl.value * 4 * math.pi) *
                                      5.0 -
                                  (_critterCtrl.value > 0 &&
                                          _critterCtrl.value < 1
                                      ? math.sin(_critterCtrl.value * math.pi) *
                                          18.0
                                      : 0.0);
                          return Transform.translate(
                            offset: Offset(dx, dy),
                            child: child,
                          );
                        },
                        child: Tooltip(
                          message: '轻触「${critter.labelZh}」',
                          waitDuration: const Duration(milliseconds: 650),
                          child: GestureDetector(
                            onTap: () {
                              if (!reduced) {
                                unawaited(_critterCtrl.forward(from: 0));
                              }
                              widget.onTapCritter();
                            },
                            child: QingyaCritterArt(
                              critter: critter,
                              size: compact ? 26 : 32,
                            ),
                          ),
                        ),
                      ),
                    ),
                    if (garden.profile.featuredBadge != null)
                      Positioned(
                        left: heroSize * 0.02,
                        top: heroSize * 0.16,
                        child: Tooltip(
                          message: garden.profile.featuredBadge!.labelZh,
                          waitDuration: const Duration(milliseconds: 650),
                          child: GestureDetector(
                            onTap: widget.onOpenDressing,
                            child: Container(
                              padding: const EdgeInsets.all(3),
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: SproutGameColors.parchmentElevated
                                    .withValues(alpha: 0.90),
                                border: Border.all(
                                  color: SproutGameColors.brassGold,
                                  width: 1.3,
                                ),
                              ),
                              child: QingyaMilestoneBadgeArt(
                                badge: garden.profile.featuredBadge!,
                                unlocked: true,
                                size: compact ? 24 : 30,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),

              // 第 7.5 层：工作台雕花抽屉下方胡桃木黄铜铭牌（手机端按桌宽自适应）
              Positioned(
                bottom: tableBottom + tableH * (compact ? 0.40 : 0.44),
                left: (w -
                        (compact
                            ? (tableW * 0.58).clamp(168.0, 208.0)
                            : 226.0)) /
                    2,
                width: compact ? (tableW * 0.58).clamp(168.0, 208.0) : 226.0,
                child: _TableWoodenSignPlaque(
                  title: heroTitle,
                  drawsUsed: math.min(drawsUsed, maxDraws),
                  drawsUnlocked: drawsUnlocked,
                  maxDraws: maxDraws,
                  pityCount: lottery.pityCount,
                  pityTarget: lottery.pityTarget > 0
                      ? lottery.pityTarget
                      : kSproutLotteryPityTarget,
                  isHarvested: widget.isHarvestedToday,
                  onTap: widget.onOpenQuests,
                ),
              ),

              // 第 7.8 层：右前石板地上的暖阳藤篮（带接地阴影，完全错开右花架桌腿！）
              Positioned(
                left: basketCenterX - basketCatSize * 0.5,
                bottom: basketBottom,
                width: basketCatSize,
                height: basketCatSize,
                child: Stack(
                  alignment: Alignment.bottomCenter,
                  children: [
                    Positioned(
                      bottom: basketCatSize * 0.12,
                      child: Container(
                        width: basketCatSize * 0.72,
                        height: 12,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(999),
                          boxShadow: [
                            BoxShadow(
                              color: const Color(0xFF26170C)
                                  .withValues(alpha: isNight ? 0.45 : 0.28),
                              blurRadius: 10,
                              spreadRadius: 1,
                            ),
                          ],
                        ),
                      ),
                    ),
                    _catState == _GreenhouseCatState.sleeping
                        ? AnimatedBuilder(
                            animation: _catPurrCtrl,
                            builder: (context, child) {
                              final t = _catPurrCtrl.value;
                              final bounce = t > 0 && t < 1
                                  ? 1.0 +
                                      math.sin(t * 3 * math.pi) *
                                          (1 - t) *
                                          0.08
                                  : 1.0;
                              return Transform.scale(
                                scale: bounce,
                                alignment: Alignment.bottomCenter,
                                child: child,
                              );
                            },
                            child: SproutScenePropHotspot(
                              tooltip: '轻点唤醒温室橘猫在花房散步',
                              glowColor: SproutGameColors.brassHighlight,
                              onTap: _handleTapCat,
                              child: QingyaDecorArt(
                                decor: SproutSceneDecor.sleepingCat,
                                width: basketCatSize,
                                height: basketCatSize,
                              ),
                            ),
                          )
                        : SproutScenePropHotspot(
                            tooltip: '轻拍藤篮唤橘猫回来休息',
                            onTap: _handleTapEmptyBasket,
                            child: QingyaDecorArt(
                              decor: SproutSceneDecor.catBasketEmpty,
                              width: basketCatSize,
                              height: basketCatSize,
                            ),
                          ),
                  ],
                ),
              ),

              // 第 7.9 层：前景石板道上流畅物理漫步的活物橘猫（6 帧全交替步态 + 同基线零抖动 + 坐姿自然转身 + 抛物线跃篮）
              if (_catState != _GreenhouseCatState.sleeping)
                Positioned(
                  left: liveCatCenterX - walkingCatSize * 0.5,
                  bottom: liveCatBottom + hopArcY + walkBob,
                  width: walkingCatSize,
                  height: walkingCatSize,
                  child: Semantics(
                    button: true,
                    label: '正在花房散步的橘猫',
                    child: MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: GestureDetector(
                        behavior: HitTestBehavior.translucent,
                        onTap: _handleTapCat,
                        child: Stack(
                          clipBehavior: Clip.none,
                          alignment: Alignment.bottomCenter,
                          children: [
                            // 跟随跳跃高度自然缩淡的地面接触影
                            Positioned(
                              bottom: 4 - hopArcY * 0.85,
                              child: Opacity(
                                opacity: (1.0 - hopArcY / 42.0).clamp(0.3, 1.0),
                                child: Container(
                                  width: walkingCatSize *
                                      (0.56 - hopArcY * 0.004),
                                  height: 10,
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(999),
                                    boxShadow: [
                                      BoxShadow(
                                        color: const Color(0xFF2B1C10)
                                            .withValues(
                                          alpha: isNight ? 0.44 : 0.28,
                                        ),
                                        blurRadius: 9,
                                        spreadRadius: 1,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            AnimatedBuilder(
                              animation: Listenable.merge([
                                _catPurrCtrl,
                                _ambientCtrl,
                              ]),
                              builder: (context, child) {
                                final t = _catPurrCtrl.value;
                                final purrBounce = t > 0 && t < 1
                                    ? 1.0 +
                                        math.sin(t * 3 * math.pi) *
                                            (1 - t) *
                                            0.08
                                    : 1.0;
                                final idleBreath = isFrontPose && !reduced
                                    ? 1.0 +
                                        math.sin(
                                                _ambientCtrl.value * 4 * math.pi) *
                                            0.015
                                    : 1.0;
                                return Transform(
                                  alignment: Alignment.bottomCenter,
                                  transform: Matrix4.diagonal3Values(
                                    purrBounce,
                                    purrBounce * idleBreath,
                                    1.0,
                                  ),
                                  child: child,
                                );
                              },
                              child: Transform.rotate(
                                angle: walkTilt,
                                alignment: Alignment.bottomCenter,
                                child: Transform(
                                  alignment: Alignment.bottomCenter,
                                  transform: Matrix4.diagonal3Values(
                                    (isFrontPose
                                            ? 1.0
                                            : (_catFacingRight ? 1.0 : -1.0)) *
                                        stretchX,
                                    squashY,
                                    1.0,
                                  ),
                                  child: QingyaDecorArt(
                                    decor: isFrontPose
                                        ? SproutSceneDecor.catSit
                                        : _kWalkFrames[frameIdx],
                                    width: walkingCatSize,
                                    height: walkingCatSize,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),

              // 第 8 层：羊皮纸花语气泡（手机端精准落在挂墙花架与主花冠之间的明朗视窗中）
              Positioned(
                left: compact
                    ? 18
                    : (w * 0.5 + heroSize * 0.30).clamp(
                        16.0,
                        math.max(16.0, w - rightShelfW - sideShelfInset - 236),
                      ),
                right: compact ? 18 : null,
                bottom: compact
                    ? (tableSurfaceBottom + heroSize * 0.90).clamp(
                        tableSurfaceBottom + 56.0,
                        math.max(
                          tableSurfaceBottom + 56.0,
                          h - compactWallShelfBottomY - 62.0,
                        ),
                      )
                    : (tableSurfaceBottom + heroSize * 0.64).clamp(
                        tableSurfaceBottom + 24,
                        math.max(
                          tableSurfaceBottom + 28,
                          h - topHudY - topHudH - 72,
                        ),
                      ),
                child: Align(
                  alignment:
                      compact ? Alignment.center : Alignment.centerLeft,
                  child: SproutGameWhisperBubble(
                    text: widget.whisper,
                    maxWidth: compact ? w - 44 : 232,
                    onTap: widget.onTapPlant,
                  ),
                ),
              ),

              // 第 9 层：顶部悬浮游戏 HUD（左：木艺黄铜状态丝带；右：同源雕花胡桃木黄铜工具托盘）
              Positioned(
                top: topHudY,
                left: compact ? 8 : 18,
                right: compact ? 8 : 18,
                child: Row(
                  children: [
                    if (widget.showBackButton && widget.onBack != null) ...[
                      SproutBrassMedallionButton(
                        icon: Icons.arrow_back_ios_new_rounded,
                        semanticLabel: '返回',
                        standalone: true,
                        compact: compact,
                        onTap: widget.onBack,
                      ),
                      SizedBox(width: compact ? 5 : 8),
                    ],
                    Flexible(
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: compact ? 178 : 396,
                        ),
                        child: SproutGameHudRibbon(
                          title: '轻芽温室',
                          treeLevel: garden.summary.treeLevel,
                          totalBlooms: garden.summary.totalBlooms,
                          streak: garden.summary.currentStreak,
                          todayScore: effectiveScore,
                          compact: compact,
                          onTap: widget.onOpenDirectory,
                        ),
                      ),
                    ),
                    const Spacer(),
                    SizedBox(width: compact ? 5 : 8),
                    SproutTopUtilityPlaque(
                      children: [
                        SproutBrassMedallionButton(
                          prop: SproutPropKind.sunDial,
                          label: compact ? null : _skyShortLabel(),
                          semanticLabel: '切换温室天光时段',
                          compact: compact,
                          onTap: widget.onCycleSkyPhase,
                        ),
                        Container(
                          width: 1,
                          height: compact ? 16 : 20,
                          margin: EdgeInsets.symmetric(
                            horizontal: compact ? 1 : 2,
                          ),
                          color: SproutGameColors.woodFrame
                              .withValues(alpha: 0.25),
                        ),
                        SproutBrassMedallionButton(
                          prop: SproutPropKind.photoCard,
                          semanticLabel: '生成温室标本卡',
                          compact: compact,
                          onTap: widget.onOpenShareCard,
                        ),
                        Container(
                          width: 1,
                          height: compact ? 16 : 20,
                          margin: EdgeInsets.symmetric(
                            horizontal: compact ? 1 : 2,
                          ),
                          color: SproutGameColors.woodFrame
                              .withValues(alpha: 0.25),
                        ),
                        SproutBrassMedallionButton(
                          icon: Icons.refresh_rounded,
                          semanticLabel: '刷新温室',
                          loading: widget.refreshing,
                          compact: compact,
                          onTap: widget.onRefresh,
                        ),
                      ],
                    ),
                  ],
                ),
              ),

              // 第 10 层：底部雕花木艺悬浮游戏操作坞
              Positioned(
                left: compact ? 8 : 18,
                right: compact ? 8 : 18,
                bottom: bottomPad + (compact ? 6 : 12),
                child: Center(
                  child: _GameBottomDock(
                    compact: compact,
                    availableDraws: availableDraws,
                    claimableQuests: claimableQuests,
                    drawingToday: widget.drawingToday,
                    unlockedVarieties: garden.unlockedVarietyCount,
                    totalVarieties: SproutVariety.values.length,
                    onOpenAlmanac: widget.onOpenAlmanac,
                    onOpenDressing: widget.onOpenDressing,
                    onOpenCalendar: widget.onOpenCalendar,
                    onOpenQuests: widget.onOpenQuests,
                    onOpenGachaHall: widget.onOpenGachaHall,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 手机竖屏专属挂墙手绘长木花架（优雅悬挂于窗棂上方，整齐陈列 5 盆花，点击任意花位直接弹窗换花换盆）。
class _CompactWallDisplayShelf extends StatelessWidget {
  const _CompactWallDisplayShelf({
    required this.entries,
    required this.hasAnyBlooms,
    required this.breezeCtrl,
    required this.ambientCtrl,
    required this.onTapSlot,
  });

  final List<SproutShowcaseEntry> entries;
  final bool hasAnyBlooms;
  final AnimationController breezeCtrl;
  final AnimationController ambientCtrl;
  final ValueChanged<int> onTapSlot;

  @override
  Widget build(BuildContext context) {
    final reduced = QingyaMotion.isReduced(context);
    return Stack(
      clipBehavior: Clip.none,
      alignment: Alignment.bottomCenter,
      children: [
        // 手绘挂墙长木板与黄铜支架
        Positioned(
          left: 4,
          right: 4,
          bottom: 16,
          height: 36,
          child: IgnorePointer(
            child: Image.asset(
              SproutSceneFurniture.displayShelf.assetPath,
              fit: BoxFit.fill,
              isAntiAlias: true,
              filterQuality: FilterQuality.high,
              errorBuilder: (_, __, ___) => Container(
                height: 12,
                decoration: BoxDecoration(
                  color: SproutGameColors.woodFrame,
                  borderRadius: BorderRadius.circular(6),
                ),
              ),
            ),
          ),
        ),
        // 5 盆陈列花并排稳坐木架上方
        Positioned(
          left: 16,
          right: 16,
          bottom: 34,
          height: 60,
          child: Row(
            children: [
              for (var i = 0; i < kSproutMaxShowcaseSlots; i++)
                Expanded(
                  child: _SideShelfSlotPlant(
                    entry: i < entries.length ? entries[i] : null,
                    slotIndex: i,
                    potSize: 56,
                    reduced: reduced,
                    hasAnyBlooms: hasAnyBlooms,
                    breezeCtrl: breezeCtrl,
                    ambientCtrl: ambientCtrl,
                    onTap: () => onTapSlot(i),
                  ),
                ),
            ],
          ),
        ),
        // 木架下方精巧的「管理花架」胡桃木牌按钮
        Positioned(
          bottom: 0,
          child: GestureDetector(
            onTap: () {
              qingyaHapticSelection();
              onTapSlot(0);
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2.5),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF6B472D), Color(0xFF472D1B)],
                ),
                borderRadius: BorderRadius.circular(99),
                border: Border.all(
                  color: const Color(0xFFD6A85C).withValues(alpha: 0.78),
                  width: 0.9,
                ),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x451D1008),
                    blurRadius: 6,
                    offset: Offset(0, 2),
                  ),
                ],
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.auto_awesome_mosaic_outlined,
                    size: 11,
                    color: Color(0xFFF6DFAB),
                  ),
                  SizedBox(width: 4),
                  Text(
                    '管理花架',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFFFFF4DC),
                      height: 1.1,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 温室左右双侧落地多层手绘花架（点击任意花位或管理按钮直接弹出独立花架换花换盆窗）。
class _SideMultiTierShelf extends StatelessWidget {
  const _SideMultiTierShelf({
    required this.assetPath,
    required this.entries,
    required this.slotStartIndex,
    required this.tierPlacements,
    required this.compact,
    required this.hasAnyBlooms,
    required this.breezeCtrl,
    required this.ambientCtrl,
    required this.onTapSlot,
    this.showManageTag = false,
    this.isCustomized = false,
  });

  final String assetPath;
  final List<SproutShowcaseEntry> entries;
  final int slotStartIndex;
  final List<(double xFrac, double bottomRatio)> tierPlacements;
  final bool compact;
  final bool hasAnyBlooms;
  final AnimationController breezeCtrl;
  final AnimationController ambientCtrl;
  final ValueChanged<int> onTapSlot;
  final bool showManageTag;
  final bool isCustomized;

  @override
  Widget build(BuildContext context) {
    final reduced = QingyaMotion.isReduced(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final sw = constraints.maxWidth;
        final sh = constraints.maxHeight;
        // 统一以花架高度计算盆栽尺寸，确保左右两侧花架上的花盆一样舒展大方！
        final potSize = compact
            ? (sh * 0.24).clamp(40.0, 54.0)
            : (sh * 0.245).clamp(68.0, 128.0);

        return Stack(
          clipBehavior: Clip.none,
          children: [
            // 花架底脚落地椭圆阴影（稳固扎根地面，彻底消除悬空感）
            if (!compact)
              Positioned(
                left: sw * 0.08,
                right: sw * 0.08,
                bottom: 2,
                height: 14,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(999),
                      boxShadow: const [
                        BoxShadow(
                          color: Color(0x4A21140B),
                          blurRadius: 12,
                          spreadRadius: 1,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            Positioned.fill(
              child: IgnorePointer(
                child: Image.asset(
                  assetPath,
                  fit: BoxFit.contain,
                  alignment: Alignment.bottomCenter,
                  isAntiAlias: true,
                  filterQuality: FilterQuality.high,
                  errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                ),
              ),
            ),
            for (var i = 0; i < tierPlacements.length; i++)
              Positioned(
                left: (sw * tierPlacements[i].$1 - potSize * 0.5)
                    .clamp(0.0, math.max(0.0, sw - potSize)),
                bottom: sh * tierPlacements[i].$2,
                width: potSize,
                height: potSize,
                child: _SideShelfSlotPlant(
                  entry: i < entries.length ? entries[i] : null,
                  slotIndex: slotStartIndex + i,
                  potSize: potSize,
                  reduced: reduced,
                  hasAnyBlooms: hasAnyBlooms,
                  breezeCtrl: breezeCtrl,
                  ambientCtrl: ambientCtrl,
                  onTap: () => onTapSlot(slotStartIndex + i),
                ),
              ),
            if (showManageTag)
              Positioned(
                left: sw * 0.14,
                right: sw * 0.10,
                bottom: sh * (compact ? 0.08 : 0.17),
                child: Center(
                  child: SproutGameButton(
                    label: compact ? '花架' : '管理花架',
                    icon: Icons.auto_awesome_mosaic_outlined,
                    tone: SproutGameButtonTone.wood,
                    compact: true,
                    onTap: () => onTapSlot(0),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _SideShelfSlotPlant extends StatelessWidget {
  const _SideShelfSlotPlant({
    required this.entry,
    required this.slotIndex,
    required this.potSize,
    required this.reduced,
    required this.hasAnyBlooms,
    required this.breezeCtrl,
    required this.ambientCtrl,
    required this.onTap,
  });

  final SproutShowcaseEntry? entry;
  final int slotIndex;
  final double potSize;
  final bool reduced;
  final bool hasAnyBlooms;
  final AnimationController breezeCtrl;
  final AnimationController ambientCtrl;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final e = entry;
    if (e == null) {
      return Center(
        child: Tooltip(
          message: hasAnyBlooms ? '点击摆放花卉与花盆' : '开花后可摆上花架',
          waitDuration: const Duration(milliseconds: 550),
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              onTap: () {
                qingyaHapticSelection();
                onTap();
              },
              child: Container(
                width: potSize * 0.56,
                height: potSize * 0.62,
                decoration: BoxDecoration(
                  color:
                      SproutGameColors.parchmentElevated.withValues(alpha: 0.24),
                  borderRadius: BorderRadius.vertical(
                    top: Radius.circular(potSize * 0.30),
                    bottom: const Radius.circular(6),
                  ),
                  border: Border.all(
                    color: SproutGameColors.parchmentElevated
                        .withValues(alpha: 0.52),
                    width: 1.0,
                  ),
                ),
                alignment: Alignment.center,
                child: Icon(
                  hasAnyBlooms ? Icons.add_rounded : Icons.eco_outlined,
                  size: 15,
                  color: SproutGameColors.parchmentElevated
                      .withValues(alpha: 0.85),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Center(
      child: Tooltip(
        message: '${e.variety.labelZh} · 点击更换花木或花盆',
        waitDuration: const Duration(milliseconds: 550),
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: () {
              qingyaHapticSelection();
              onTap();
            },
            child: AnimatedBuilder(
              animation: Listenable.merge([ambientCtrl, breezeCtrl]),
              builder: (context, child) {
                final phase = slotIndex * 0.72;
                final sway = reduced
                    ? 0.0
                    : math.sin(ambientCtrl.value * 2 * math.pi + phase) *
                            0.014 +
                        (breezeCtrl.value > 0 && breezeCtrl.value < 1
                            ? math.sin(breezeCtrl.value * 5 * math.pi + phase) *
                                (1 - breezeCtrl.value) *
                                0.08
                            : 0.0);
                return Transform.rotate(
                  angle: sway,
                  alignment: Alignment.bottomCenter,
                  child: child,
                );
              },
              child: QingyaPottedSprout(
                stage: SproutStage.bloom,
                variety: e.variety,
                pot: e.pot,
                mood: SproutMood.done,
                size: potSize,
                animate: false,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 工作台抽屉下方雕花胡桃木镶黄铜标本铭牌（与工作台木纹、顶栏黄铜挂件统一工艺，彻底取代拉伸变形的木签图）。
class _TableWoodenSignPlaque extends StatefulWidget {
  const _TableWoodenSignPlaque({
    required this.title,
    required this.drawsUsed,
    required this.drawsUnlocked,
    required this.maxDraws,
    required this.pityCount,
    required this.pityTarget,
    required this.isHarvested,
    required this.onTap,
  });

  final String title;
  final int drawsUsed;
  final int drawsUnlocked;
  final int maxDraws;
  final int pityCount;
  final int pityTarget;
  final bool isHarvested;
  final VoidCallback onTap;

  @override
  State<_TableWoodenSignPlaque> createState() => _TableWoodenSignPlaqueState();
}

class _TableWoodenSignPlaqueState extends State<_TableWoodenSignPlaque> {
  bool _hovered = false;

  Widget _rivet() => Container(
        width: 4.0,
        height: 4.0,
        decoration: const BoxDecoration(
          shape: BoxShape.circle,
          gradient: RadialGradient(
            center: Alignment(-0.3, -0.3),
            colors: [Color(0xFFFFF1C7), Color(0xFFB57F32)],
          ),
          boxShadow: [
            BoxShadow(color: Color(0x661C0E05), blurRadius: 1.5),
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: () {
          qingyaHapticSelection();
          widget.onTap();
        },
        child: AnimatedContainer(
          duration: QingyaMotion.duration(
            context,
            const Duration(milliseconds: 140),
          ),
          transform: Matrix4.translationValues(0, _hovered ? -1.5 : 0, 0),
          padding: const EdgeInsets.all(3.2),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(11),
            gradient: const LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0xFF5D3D25), Color(0xFF3A2315)],
            ),
            border: Border.all(
              color: _hovered
                  ? const Color(0xFFE3B96A)
                  : const Color(0xFF28160C),
              width: 1.4,
            ),
            boxShadow: [
              BoxShadow(
                color: const Color(0xFF1A0E06)
                    .withValues(alpha: _hovered ? 0.55 : 0.42),
                blurRadius: _hovered ? 12 : 8,
                offset: const Offset(0, 3),
              ),
            ],
          ),
          child: Container(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: const Color(0xFFD6A85C).withValues(alpha: 0.65),
                width: 0.9,
              ),
              gradient: const LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Color(0xFF4D311D), Color(0xFF362012)],
              ),
            ),
            child: Stack(
              children: [
                Positioned(top: -1, left: -7, child: _rivet()),
                Positioned(top: -1, right: -7, child: _rivet()),
                Positioned(bottom: -1, left: -7, child: _rivet()),
                Positioned(bottom: -1, right: -7, child: _rivet()),
                Center(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              widget.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w800,
                                color: Color(0xFFFFF5E0),
                                letterSpacing: 0.4,
                                height: 1.15,
                                shadows: [
                                  Shadow(
                                    color: Color(0x881A0E06),
                                    blurRadius: 2,
                                    offset: Offset(0, 1),
                                  ),
                                ],
                              ),
                            ),
                            if (widget.isHarvested) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5.5,
                                  vertical: 1.5,
                                ),
                                decoration: BoxDecoration(
                                  color: const Color(0x2E7AD195),
                                  borderRadius: BorderRadius.circular(99),
                                  border: Border.all(
                                    color: const Color(0x707AD195),
                                    width: 0.7,
                                  ),
                                ),
                                child: const Text(
                                  '已收录',
                                  style: TextStyle(
                                    fontSize: 9,
                                    fontWeight: FontWeight.w700,
                                    color: Color(0xFFB5F0C5),
                                    height: 1.1,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 4),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (var i = 1; i <= widget.maxDraws; i++) ...[
                              Container(
                                width: 6.8,
                                height: 6.8,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: i <= widget.drawsUsed
                                      ? const Color(0xFF72C98A)
                                      : (i <= widget.drawsUnlocked
                                          ? const Color(0xFFF3BF58)
                                          : const Color(0x45FFF2D6)),
                                  border: Border.all(
                                    color: const Color(0x88E5B869),
                                    width: 0.7,
                                  ),
                                ),
                              ),
                              if (i < widget.maxDraws)
                                const SizedBox(width: 4.5),
                            ],
                            const SizedBox(width: 8),
                            Text(
                              '保底 ${widget.pityCount} / ${widget.pityTarget}',
                              style: const TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w700,
                                color: Color(0xFFE7C792),
                                fontFeatures: kTabularFigures,
                                height: 1.1,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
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

/// 底部雕花木艺悬浮游戏操作坞。
class _GameBottomDock extends StatelessWidget {
  const _GameBottomDock({
    required this.compact,
    required this.availableDraws,
    required this.claimableQuests,
    required this.drawingToday,
    required this.unlockedVarieties,
    required this.totalVarieties,
    required this.onOpenAlmanac,
    required this.onOpenDressing,
    required this.onOpenCalendar,
    required this.onOpenQuests,
    required this.onOpenGachaHall,
  });

  final bool compact;
  final int availableDraws;
  final int claimableQuests;
  final bool drawingToday;
  final int unlockedVarieties;
  final int totalVarieties;
  final VoidCallback onOpenAlmanac;
  final VoidCallback onOpenDressing;
  final VoidCallback onOpenCalendar;
  final VoidCallback onOpenQuests;
  final VoidCallback onOpenGachaHall;

  @override
  Widget build(BuildContext context) {
    final iconSize = compact ? 24.0 : 32.0;
    final row = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _DockItem(
          prop: SproutPropKind.almanac,
          label: '图鉴',
          subBadge: compact ? null : '$unlockedVarieties/$totalVarieties',
          iconSize: iconSize,
          compact: compact,
          onTap: onOpenAlmanac,
        ),
        SizedBox(width: compact ? 2 : 6),
        _DockItem(
          prop: SproutPropKind.potRack,
          label: '装扮',
          iconSize: iconSize,
          compact: compact,
          onTap: onOpenDressing,
        ),
        SizedBox(width: compact ? 2 : 6),
        _DockItem(
          prop: SproutPropKind.calendarBoard,
          label: '日历',
          iconSize: iconSize,
          compact: compact,
          onTap: onOpenCalendar,
        ),
        SizedBox(width: compact ? 2 : 6),
        _DockItem(
          prop: SproutPropKind.questScroll,
          label: '任务',
          dotBadge: claimableQuests > 0 ? '+$claimableQuests' : null,
          iconSize: iconSize,
          compact: compact,
          onTap: onOpenQuests,
        ),
        Container(
          width: 1.2,
          height: compact ? 26 : 30,
          margin: EdgeInsets.symmetric(horizontal: compact ? 5 : 10),
          color: SproutGameColors.woodFrame.withValues(alpha: 0.28),
        ),
        SproutGameButton(
          label: drawingToday ? '祈愿中…' : '祈愿抽花',
          prop: SproutPropKind.wishTicket,
          badgeText: availableDraws > 0 ? '余$availableDraws抽' : null,
          tone: SproutGameButtonTone.gold,
          compact: compact,
          loading: drawingToday,
          onTap: drawingToday ? null : onOpenGachaHall,
        ),
      ],
    );

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 7 : 14,
        vertical: compact ? 5 : 8,
      ),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Color(0xF8FDF7EA),
            Color(0xF5EFE2C9),
          ],
        ),
        borderRadius: BorderRadius.circular(compact ? 18 : 20),
        border: Border.all(
          color: const Color(0xFF7B573A),
          width: 1.8,
        ),
        boxShadow: const [
          BoxShadow(
            color: Color(0xFF543925),
            offset: Offset(0, 3),
            blurRadius: 0,
          ),
          BoxShadow(
            color: Color(0x551D1209),
            blurRadius: 16,
            offset: Offset(0, 7),
          ),
        ],
      ),
      child: compact
          ? FittedBox(
              fit: BoxFit.scaleDown,
              child: row,
            )
          : SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: row,
            ),
    );
  }
}

class _DockItem extends StatefulWidget {
  const _DockItem({
    required this.prop,
    required this.label,
    required this.iconSize,
    required this.onTap,
    this.compact = false,
    this.subBadge,
    this.dotBadge,
  });

  final SproutPropKind prop;
  final String label;
  final String? subBadge;
  final String? dotBadge;
  final double iconSize;
  final bool compact;
  final VoidCallback onTap;

  @override
  State<_DockItem> createState() => _DockItemState();
}

class _DockItemState extends State<_DockItem> {
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() {
        _hovered = false;
        _pressed = false;
      }),
      child: GestureDetector(
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        onTap: () {
          qingyaHapticSelection();
          widget.onTap();
        },
        child: AnimatedContainer(
          duration: QingyaMotion.duration(
            context,
            const Duration(milliseconds: 120),
          ),
          transform: Matrix4.translationValues(0, _pressed ? 1.4 : 0, 0),
          padding: EdgeInsets.symmetric(
            horizontal: widget.compact ? 6 : 10,
            vertical: 4,
          ),
          decoration: BoxDecoration(
            color: _hovered ? const Color(0x228C6242) : Colors.transparent,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: _hovered
                  ? SproutGameColors.woodFrame.withValues(alpha: 0.32)
                  : Colors.transparent,
            ),
          ),
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  QingyaPropArt(prop: widget.prop, size: widget.iconSize),
                  const SizedBox(height: 2),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        widget.label,
                        style: const TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: SproutGameColors.inkPrimary,
                          height: 1.1,
                        ),
                      ),
                      if (widget.subBadge != null) ...[
                        const SizedBox(width: 3),
                        Text(
                          widget.subBadge!,
                          style: const TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: SproutGameColors.inkMuted,
                            fontFeatures: kTabularFigures,
                            height: 1.1,
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
              if (widget.dotBadge != null)
                Positioned(
                  top: -4,
                  right: -8,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: SproutGameColors.waxSealRed,
                      borderRadius: BorderRadius.circular(99),
                      border: Border.all(
                        color: const Color(0xFFFFF6E3),
                        width: 1.1,
                      ),
                    ),
                    child: Text(
                      widget.dotBadge!,
                      style: const TextStyle(
                        fontSize: 9,
                        fontWeight: FontWeight.w800,
                        color: Colors.white,
                        height: 1.1,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 温室玻璃穹顶与窗外动态背景氛围绘制器（位于背景图层之上、家具之后，赋予全景真实呼吸生命力）：
/// - 静夜：穹顶 36 颗异步闪烁繁星与十字星芒、周期划过夜空的流星、缓缓飘动的银蓝云霭与柔和月光束
/// - 晨光 / 晴昼：斜穿穹顶的多层丁达尔光束呼吸摇曳、缓缓流淌的白云薄雾与远景飞舞粉蝶
/// - 暮霞：低斜橙金落日余晖光柱与流动暖橘晚霞云缕
class _GreenhouseSkyMotionPainter extends CustomPainter {
  const _GreenhouseSkyMotionPainter({
    required this.skyPhase,
    required this.ambientT,
    required this.breezeT,
  });

  final GreenhouseSkyPhase skyPhase;
  final double ambientT;
  final double breezeT;

  @override
  void paint(Canvas canvas, Size size) {
    final t = ambientT;
    final twoPi = 2 * math.pi;
    final breath = 0.72 + 0.28 * math.sin(t * twoPi);
    final breezeSway = breezeT > 0 && breezeT < 1
        ? math.sin(breezeT * 3 * math.pi) * (1 - breezeT) * 28.0
        : 0.0;

    // 1. 顶部玻璃穹顶缓缓流动的云霭 / 夜幕薄雾
    final cloudColor = switch (skyPhase) {
      GreenhouseSkyPhase.morning => const Color(0xFFFFF8E6),
      GreenhouseSkyPhase.day => const Color(0xFFFFFFFF),
      GreenhouseSkyPhase.dusk => const Color(0xFFFFC58F),
      GreenhouseSkyPhase.night => const Color(0xFF9AC0E8),
    };
    final cloudAlpha = switch (skyPhase) {
      GreenhouseSkyPhase.morning => 0.14,
      GreenhouseSkyPhase.day => 0.13,
      GreenhouseSkyPhase.dusk => 0.16,
      GreenhouseSkyPhase.night => 0.09,
    };
    for (var i = 0; i < 4; i++) {
      final prog = (t + i * 0.25) % 1.0;
      final cx = size.width * (-0.12 + prog * 1.24);
      final cy = size.height * (0.08 + (i % 2) * 0.075);
      final rx = size.width * (0.16 + (i % 3) * 0.045);
      final ry = size.height * 0.055;
      final fade = math.sin(prog * math.pi).clamp(0.0, 1.0);
      final paint = Paint()
        ..shader = RadialGradient(
          colors: [
            cloudColor.withValues(alpha: cloudAlpha * fade),
            cloudColor.withValues(alpha: 0.0),
          ],
        ).createShader(
          Rect.fromCenter(center: Offset(cx, cy), width: rx * 2, height: ry * 2),
        );
      canvas.drawOval(
        Rect.fromCenter(center: Offset(cx, cy), width: rx * 2, height: ry * 2),
        paint,
      );
    }

    // 2. 分时段动态天光与星象
    if (skyPhase == GreenhouseSkyPhase.night) {
      // 穹顶闪烁星群（36 颗，整数倍频率保证 14s 循环无缝衔接）
      for (var i = 0; i < 36; i++) {
        final sx = ((i * 0.6180339887) % 1.0) * size.width;
        final sy = (0.025 + ((i * 0.3717) % 0.315)) * size.height;
        final freq = 2 + (i % 3);
        final phase = i * 1.13;
        final twinkle =
            0.22 + 0.78 * (0.5 + 0.5 * math.sin(t * twoPi * freq + phase));
        final isWarm = i % 4 == 0;
        final starColor =
            isWarm ? const Color(0xFFFFF1C7) : const Color(0xFFD6EAFF);
        final r = 1.0 + (i % 3) * 0.55;

        canvas.drawCircle(
          Offset(sx, sy),
          r * 2.8,
          Paint()
            ..color =
                starColor.withValues(alpha: (0.20 * twinkle).clamp(0.0, 0.28)),
        );
        canvas.drawCircle(
          Offset(sx, sy),
          r,
          Paint()
            ..color =
                starColor.withValues(alpha: (0.92 * twinkle).clamp(0.0, 0.95)),
        );

        if (i % 5 == 0 && twinkle > 0.58) {
          final arm = (4.0 + (i % 3) * 2.2) * twinkle;
          final rayPaint = Paint()
            ..color = starColor.withValues(alpha: 0.62 * twinkle)
            ..strokeWidth = 0.9
            ..strokeCap = StrokeCap.round;
          canvas.drawLine(Offset(sx - arm, sy), Offset(sx + arm, sy), rayPaint);
          canvas.drawLine(Offset(sx, sy - arm), Offset(sx, sy + arm), rayPaint);
        }
      }

      // 两段周期划过穹顶的纤细流星
      for (final meteor in const <(double startT, double x0, double y0, double dx, double dy)>[
        (0.14, 0.74, 0.06, -0.22, 0.14),
        (0.64, 0.34, 0.05, 0.20, 0.13),
      ]) {
        final local = (t - meteor.$1) / 0.085;
        if (local > 0.0 && local < 1.0) {
          final ease = Curves.easeOut.transform(local);
          final alpha = math.sin(local * math.pi).clamp(0.0, 1.0);
          final head = Offset(
            size.width * (meteor.$2 + meteor.$4 * ease),
            size.height * (meteor.$3 + meteor.$5 * ease),
          );
          final tail = Offset(
            size.width * (meteor.$2 + meteor.$4 * math.max(0.0, ease - 0.36)),
            size.height * (meteor.$3 + meteor.$5 * math.max(0.0, ease - 0.36)),
          );
          final trailPaint = Paint()
            ..shader = LinearGradient(
              begin: Alignment.centerLeft,
              end: Alignment.centerRight,
              colors: [
                const Color(0xFFFFFFFF).withValues(alpha: 0.92 * alpha),
                const Color(0xFFA9D6FF).withValues(alpha: 0.38 * alpha),
                Colors.transparent,
              ],
            ).createShader(Rect.fromPoints(head, tail))
            ..strokeWidth = 1.8
            ..strokeCap = StrokeCap.round;
          canvas.drawLine(head, tail, trailPaint);
          canvas.drawCircle(
            head,
            2.2,
            Paint()..color = Colors.white.withValues(alpha: 0.95 * alpha),
          );
        }
      }

      // 穹顶斜洒而下的柔和月光柱
      for (var i = 0; i < 2; i++) {
        final sway = math.sin(t * twoPi + i * 1.9) * 18.0 + breezeSway * 0.5;
        final xStart = size.width * (i == 0 ? 0.52 : 0.68) + sway;
        final beamW = size.width * (i == 0 ? 0.15 : 0.11);
        final beamPaint = Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              const Color(0xFFC8E3FF).withValues(alpha: 0.12 * breath),
              const Color(0xFFA3CCF5).withValues(alpha: 0.04 * breath),
              Colors.transparent,
            ],
          ).createShader(Rect.fromLTWH(0, 0, size.width, size.height * 0.72));
        final path = Path()
          ..moveTo(xStart, 0)
          ..lineTo(xStart + beamW, 0)
          ..lineTo(
            xStart - size.width * 0.16 + beamW * 1.4,
            size.height * 0.72,
          )
          ..lineTo(xStart - size.width * 0.16, size.height * 0.72)
          ..close();
        canvas.drawPath(path, beamPaint);
      }
    } else {
      // 晨光 / 晴昼 / 暮霞：多层斜射丁达尔体积光束（随微风与呼吸节奏缓缓摇曳）
      final beamColor = switch (skyPhase) {
        GreenhouseSkyPhase.morning => const Color(0xFFFFF2CC),
        GreenhouseSkyPhase.day => const Color(0xFFFFFCE8),
        GreenhouseSkyPhase.dusk => const Color(0xFFFFBA73),
        GreenhouseSkyPhase.night => const Color(0xFFA7D2FF),
      };
      final baseAlpha = switch (skyPhase) {
        GreenhouseSkyPhase.morning => 0.16,
        GreenhouseSkyPhase.day => 0.14,
        GreenhouseSkyPhase.dusk => 0.19,
        GreenhouseSkyPhase.night => 0.10,
      };
      for (var i = 0; i < 4; i++) {
        final sway = math.sin(t * twoPi + i * 1.55) * 22.0 + breezeSway;
        final pulse = 0.68 + 0.32 * math.sin(t * twoPi * 2 + i * 1.2);
        final x0 = size.width * (0.08 + i * 0.21) + sway;
        final topW = size.width * (0.09 + (i % 2) * 0.045);
        final slant =
            size.width * (skyPhase == GreenhouseSkyPhase.dusk ? 0.30 : 0.22);
        final rayPaint = Paint()
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              beamColor.withValues(alpha: baseAlpha * pulse),
              beamColor.withValues(alpha: baseAlpha * 0.38 * pulse),
              beamColor.withValues(alpha: 0.0),
            ],
          ).createShader(Rect.fromLTWH(0, 0, size.width, size.height * 0.82));
        final ray = Path()
          ..moveTo(x0, 0)
          ..lineTo(x0 + topW, 0)
          ..lineTo(x0 + slant + topW * 1.55, size.height * 0.82)
          ..lineTo(x0 + slant, size.height * 0.82)
          ..close();
        canvas.drawPath(ray, rayPaint);
      }

      // 窗外缓缓掠过的远景剪影蝴蝶（仅晨光/晴昼）
      if (skyPhase == GreenhouseSkyPhase.morning ||
          skyPhase == GreenhouseSkyPhase.day) {
        for (var b = 0; b < 3; b++) {
          final prog = (t + b * 0.33) % 1.0;
          final bx = size.width * (0.12 + prog * 0.76);
          final by = size.height * (0.32 + b * 0.08) +
              math.sin(prog * 6 * math.pi + b) * 16.0;
          final flap = 0.35 + 0.65 * math.sin(t * twoPi * 16 + b * 2.1).abs();
          final fade = math.sin(prog * math.pi).clamp(0.0, 1.0);
          final bColor = b == 1
              ? const Color(0xFFFFD8A8).withValues(alpha: 0.42 * fade)
              : const Color(0xFFFFF8E8).withValues(alpha: 0.46 * fade);
          canvas.save();
          canvas.translate(bx, by);
          canvas.rotate(math.cos(prog * 6 * math.pi + b) * 0.22);
          final wingPaint = Paint()..color = bColor;
          canvas.drawOval(
            Rect.fromCenter(
              center: const Offset(-3.2, -1.5),
              width: 6.5 * flap,
              height: 4.5,
            ),
            wingPaint,
          );
          canvas.drawOval(
            Rect.fromCenter(
              center: const Offset(3.2, -1.5),
              width: 6.5 * flap,
              height: 4.5,
            ),
            wingPaint,
          );
          canvas.restore();
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _GreenhouseSkyMotionPainter oldDelegate) =>
      oldDelegate.skyPhase != skyPhase ||
      oldDelegate.ambientT != ambientT ||
      oldDelegate.breezeT != breezeT;
}

/// 温室前景动态氛围层（黄铜提灯摇曳暖晕、旋转水彩花瓣、呼吸流萤、喷雾细滴与橘猫飘心）。
class _GreenhouseGameAtmospherePainter extends CustomPainter {
  const _GreenhouseGameAtmospherePainter({
    required this.skyPhase,
    required this.variety,
    required this.ambientT,
    required this.breezeT,
    required this.mistT,
    required this.catPurrT,
    required this.heroCenter,
    required this.catCenter,
    required this.lanternCenter,
  });

  final GreenhouseSkyPhase skyPhase;
  final SproutVariety? variety;
  final double ambientT;
  final double breezeT;
  final double mistT;
  final double catPurrT;
  final Offset heroCenter;
  final Offset catCenter;
  final Offset lanternCenter;

  Color _petalColor() {
    if (skyPhase == GreenhouseSkyPhase.night) {
      return const Color(0xFFC8F7B5);
    }
    return switch (variety) {
      SproutVariety.sakura ||
      SproutVariety.cnPeach ||
      SproutVariety.cnPeony ||
      SproutVariety.cnBegonia =>
        const Color(0xFFF6B5C6),
      SproutVariety.wisteria => const Color(0xFFD8B4FE),
      SproutVariety.frost || SproutVariety.cloud => const Color(0xFFBAE6FD),
      SproutVariety.golden ||
      SproutVariety.cnOsmanthus ||
      SproutVariety.cnYingchun =>
        const Color(0xFFFDE68A),
      _ => const Color(0xFFFFF3C9),
    };
  }

  @override
  void paint(Canvas canvas, Size size) {
    final twoPi = 2 * math.pi;
    final flicker = 0.82 +
        0.12 * math.sin(ambientT * twoPi * 3) +
        0.06 * math.cos(ambientT * twoPi * 7);

    // 黄铜提灯暖光摇曳光晕（静夜与暮霞自动亮起，温暖桌面一隅）
    if (skyPhase == GreenhouseSkyPhase.night ||
        skyPhase == GreenhouseSkyPhase.dusk) {
      final strength = skyPhase == GreenhouseSkyPhase.night ? 1.0 : 0.62;
      final outerGlow = Paint()
        ..shader = RadialGradient(
          colors: [
            const Color(0xFFFFD478).withValues(alpha: 0.34 * flicker * strength),
            const Color(0xFFFFA840).withValues(alpha: 0.14 * flicker * strength),
            Colors.transparent,
          ],
        ).createShader(Rect.fromCircle(center: lanternCenter, radius: 155));
      canvas.drawCircle(lanternCenter, 155, outerGlow);

      final coreGlow = Paint()
        ..shader = RadialGradient(
          colors: [
            const Color(0xFFFFF6D6).withValues(alpha: 0.55 * flicker * strength),
            const Color(0xFFFFC252).withValues(alpha: 0.0),
          ],
        ).createShader(Rect.fromCircle(center: lanternCenter, radius: 34));
      canvas.drawCircle(lanternCenter, 34, coreGlow);
    }

    final particleColor = _petalColor();
    final isNight = skyPhase == GreenhouseSkyPhase.night;
    final breezeBoost = breezeT > 0 && breezeT < 1
        ? math.sin(breezeT * math.pi) * 86.0
        : 0.0;

    if (isNight) {
      // 22 只在花房窗棂与花架间轻舞的呼吸流萤（闭环轨迹零跳变）
      for (var i = 0; i < 22; i++) {
        final seed = i * 1.43;
        final baseX = size.width * (0.06 + ((i * 0.618034) % 0.88));
        final baseY = size.height * (0.18 + ((i * 0.317) % 0.64));
        final x = (baseX +
                math.sin(ambientT * twoPi + seed) * (24.0 + (i % 4) * 8.0) +
                breezeBoost * 0.7) %
            size.width;
        final y = baseY +
            math.cos(ambientT * twoPi * 2 + seed * 1.3) *
                (12.0 + (i % 3) * 5.0);
        final blinkFreq = 2 + (i % 3);
        final glow = 0.20 +
            0.80 * (0.5 + 0.5 * math.sin(ambientT * twoPi * blinkFreq + seed));
        final r = 1.9 + (i % 3) * 0.8;
        final c = i % 3 == 0 ? const Color(0xFFFFE796) : particleColor;
        canvas.drawCircle(
          Offset(x, y),
          r * 4.2,
          Paint()
            ..shader = RadialGradient(
              colors: [
                c.withValues(alpha: (0.42 * glow).clamp(0.0, 0.45)),
                c.withValues(alpha: 0.0),
              ],
            ).createShader(
              Rect.fromCircle(center: Offset(x, y), radius: r * 4.2),
            ),
        );
        canvas.drawCircle(
          Offset(x, y),
          r,
          Paint()
            ..color = const Color(0xFFFFFCEB)
                .withValues(alpha: (0.92 * glow).clamp(0.0, 0.95)),
        );
      }
    } else {
      // 14 片随风轻旋飘落的水彩花瓣
      for (var i = 0; i < 14; i++) {
        final seed = i * 1.61;
        final prog = (ambientT + i / 14.0) % 1.0;
        final x = (size.width * (0.06 + (i * 0.069) % 0.88) +
                math.sin(prog * twoPi + seed) * 34.0 +
                breezeBoost) %
            size.width;
        final y = size.height * (0.04 + prog * 0.84);
        final alpha = (0.56 * math.sin(prog * math.pi)).clamp(0.0, 0.65);
        final rot = prog * twoPi * 2 + seed;
        final pw = 5.4 + (i % 3) * 1.6;
        final ph = 2.8 + (i % 2) * 1.0;
        canvas.save();
        canvas.translate(x, y);
        canvas.rotate(rot);
        canvas.drawOval(
          Rect.fromCenter(center: Offset.zero, width: pw, height: ph),
          Paint()..color = particleColor.withValues(alpha: alpha),
        );
        canvas.restore();
      }

      // 14 粒在光柱中缓缓浮沉的暖金光尘
      for (var i = 0; i < 14; i++) {
        final seed = i * 2.13;
        final x = (size.width * (0.12 + ((i * 0.471) % 0.76)) +
                math.sin(ambientT * twoPi + seed) * 18.0 +
                breezeBoost * 0.45) %
            size.width;
        final y = size.height * (0.14 + ((i * 0.293) % 0.62)) +
            math.cos(ambientT * twoPi + seed) * 14.0;
        final shimmer =
            0.18 + 0.52 * (0.5 + 0.5 * math.sin(ambientT * twoPi * 3 + seed));
        final r = 1.4 + (i % 3) * 0.55;
        canvas.drawCircle(
          Offset(x, y),
          r * 2.4,
          Paint()
            ..color = const Color(0xFFFFF3C4).withValues(alpha: shimmer * 0.30),
        );
        canvas.drawCircle(
          Offset(x, y),
          r,
          Paint()..color = const Color(0xFFFFFAE6).withValues(alpha: shimmer),
        );
      }
    }

    if (mistT > 0 && mistT < 1) {
      final fade = math.sin(mistT * math.pi);
      for (var i = 0; i < 18; i++) {
        final angle = -math.pi * 0.82 + (i / 17.0) * math.pi * 0.64;
        final dist = 24.0 + mistT * (58.0 + (i % 4) * 16.0);
        final pos = heroCenter +
            Offset(
              math.cos(angle) * dist,
              math.sin(angle) * dist - 14 + mistT * 22.0,
            );
        canvas.drawCircle(
          pos,
          2.0 + (i % 3) * 0.9,
          Paint()
            ..color = const Color(0xFFBDF5EE)
                .withValues(alpha: (0.72 * fade).clamp(0.0, 0.8)),
        );
      }
    }

    if (catPurrT > 0 && catPurrT < 1) {
      final fade = math.sin(catPurrT * math.pi);
      for (var i = 0; i < 3; i++) {
        final delay = i * 0.14;
        final localT = ((catPurrT - delay) / (1.0 - delay)).clamp(0.0, 1.0);
        if (localT <= 0) continue;
        final offset = Offset(
          (i - 1) * 16.0 + math.sin(localT * 3 * math.pi) * 4.0,
          -18.0 - localT * 42.0,
        );
        final center = catCenter + offset;
        final r = 4.6 + (i == 1 ? 1.4 : 0.0);
        final p = Paint()
          ..color = const Color(0xFFE7786B)
              .withValues(alpha: (0.85 * fade).clamp(0.0, 0.9));
        final heart = Path()
          ..moveTo(center.dx, center.dy + r * 0.8)
          ..cubicTo(
            center.dx - r * 1.4,
            center.dy - r * 0.2,
            center.dx - r * 0.8,
            center.dy - r * 1.2,
            center.dx,
            center.dy - r * 0.35,
          )
          ..cubicTo(
            center.dx + r * 0.8,
            center.dy - r * 1.2,
            center.dx + r * 1.4,
            center.dy - r * 0.2,
            center.dx,
            center.dy + r * 0.8,
          );
        canvas.drawPath(heart, p);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _GreenhouseGameAtmospherePainter oldDelegate) =>
      oldDelegate.skyPhase != skyPhase ||
      oldDelegate.variety != variety ||
      oldDelegate.ambientT != ambientT ||
      oldDelegate.breezeT != breezeT ||
      oldDelegate.mistT != mistT ||
      oldDelegate.catPurrT != catPurrT ||
      oldDelegate.heroCenter != heroCenter ||
      oldDelegate.catCenter != catCenter;
}
