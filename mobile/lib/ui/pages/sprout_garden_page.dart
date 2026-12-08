import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/export/sprout_card_exporter.dart';
import '../../data/repo/sprout_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../data/repo/usage_repository.dart';
import '../../domain/formatters.dart';
import '../../domain/sprout_garden.dart';
import '../../domain/sprout_growth.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/skeleton.dart';
import '../widgets/common/sprout_art.dart';

/// 轻芽温室：克制通透的今日主舞台、连续陈列花架、无框轻盈日历与三大典藏馆。
class SproutGardenPage extends ConsumerStatefulWidget {
  const SproutGardenPage({super.key, this.managedByShell = false});

  final bool managedByShell;

  @override
  ConsumerState<SproutGardenPage> createState() => _SproutGardenPageState();
}

class _SproutGardenPageState extends ConsumerState<SproutGardenPage>
    with TickerProviderStateMixin {
  int _collectionTab = 0; // 0: 品种图鉴, 1: 里程碑徽章, 2: 花器装扮
  int _tapCount = 0;
  DateTime? _selectedMonth;
  String? _newlyStampedDay;
  bool _drawingToday = false;

  late final AnimationController _plantBounceCtrl;
  late final AnimationController _sealStampCtrl;
  late final SproutGardenNotifier _sproutRepo;

  @override
  void initState() {
    super.initState();
    _sproutRepo = ref.read(sproutGardenProvider.notifier);
    _plantBounceCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 480),
    );
    _sealStampCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 560),
      value: 1.0,
    );
    if (!widget.managedByShell) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _sproutRepo.setPageVisible(true);
      });
    }
  }

  @override
  void dispose() {
    if (!widget.managedByShell) {
      _sproutRepo.setPageVisible(false);
    }
    _plantBounceCtrl.dispose();
    _sealStampCtrl.dispose();
    super.dispose();
  }

  List<DateTime> _monthsFrom(List<SproutDaySpecimen> days) {
    final seen = <String, DateTime>{};
    for (final d in days) {
      final parsed = DateTime.tryParse(d.day);
      if (parsed == null) continue;
      final key = '${parsed.year}-${parsed.month}';
      seen.putIfAbsent(key, () => DateTime(parsed.year, parsed.month, 1));
    }
    final list = seen.values.toList()..sort((a, b) => a.compareTo(b));
    if (list.isEmpty) {
      final now = DateTime.now();
      return [DateTime(now.year, now.month, 1)];
    }
    return list;
  }

  Future<void> _refresh() async {
    await ref.read(sproutGardenProvider.notifier).refresh(silent: false);
  }

  void _showSnack(String message, {bool isError = false}) {
    if (!mounted) return;
    final c = context.qingya;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: isError ? c.confirm : null,
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  void _triggerPlantBounce() {
    qingyaHapticSelection();
    setState(() => _tapCount++);
    if (!MediaQuery.disableAnimationsOf(context)) {
      unawaited(_plantBounceCtrl.forward(from: 0));
    }
  }

  Future<void> _handleEquipPot(SproutPot pot) async {
    try {
      await ref.read(sproutGardenProvider.notifier).equipPot(pot);
      _showSnack('已换上「${pot.labelZh}」');
    } catch (e) {
      _showSnack('切换花盆失败：$e', isError: true);
    }
  }

  Future<void> _handleFeatureBadge(SproutBadgeKind? badge) async {
    try {
      await ref.read(sproutGardenProvider.notifier).setFeaturedBadge(badge);
      _showSnack(
        badge == null ? '已取消展示徽章' : '已设为展示角标',
      );
    } catch (e) {
      _showSnack('更新展示徽章失败：$e', isError: true);
    }
  }

  Future<void> _handleHarvestDay(String day, {bool isToday = false}) async {
    try {
      qingyaHapticLight();
      if (isToday && mounted) {
        setState(() => _newlyStampedDay = day);
        if (!MediaQuery.disableAnimationsOf(context)) {
          unawaited(_sealStampCtrl.forward(from: 0));
        }
      }
      await ref.read(sproutGardenProvider.notifier).harvestDay(day);
      _showSnack('今日标本已收录至花架');
    } catch (e) {
      _showSnack('收录失败：$e', isError: true);
    }
  }

  Future<void> _handleTogglePin(String day, bool nextPinned) async {
    try {
      qingyaHapticSelection();
      await ref.read(sproutGardenProvider.notifier).togglePinDay(day, nextPinned);
      _showSnack(nextPinned ? '已置顶至精选花架' : '已取消花架置顶');
    } catch (e) {
      _showSnack('更新置顶失败：$e', isError: true);
    }
  }

  Future<void> _handleDrawToday() async {
    if (_drawingToday) return;
    setState(() => _drawingToday = true);
    try {
      qingyaHapticLight();
      final res = await ref.read(sproutGardenProvider.notifier).drawToday();
      if (!mounted) return;
      _triggerPlantBounce();
      await showDialog<void>(
        context: context,
        useRootNavigator: true,
        barrierColor: Colors.black.withValues(alpha: 0.50),
        builder: (ctx) => _SproutDrawRevealDialog(
          result: res,
          pot: res.garden.profile.equippedPot,
        ),
      );
    } catch (e) {
      _showSnack('抽花失败：$e', isError: true);
    } finally {
      if (mounted) setState(() => _drawingToday = false);
    }
  }

  void _openDayDetail(
    SproutDaySpecimen specimen,
    SproutPot pot, {
    required bool isToday,
  }) {
    unawaited(
      showQingyaAdaptiveSheet<void>(
        context: context,
        desktopMaxWidth: 460,
        builder: (ctx) => _DaySpecimenDetailSheet(
          specimen: specimen,
          pot: pot,
          onSaveNote: (text) async {
            await ref
                .read(sproutGardenProvider.notifier)
                .saveDayNote(specimen.day, text);
            _showSnack('手记已保存');
          },
          onHarvest: specimen.isBloom && !specimen.isHarvested
              ? () => _handleHarvestDay(specimen.day, isToday: isToday)
              : null,
          onTogglePin: specimen.isBloom
              ? (nextPinned) => _handleTogglePin(specimen.day, nextPinned)
              : null,
        ),
      ),
    );
  }

  void _openShareCard(SproutGardenSnapshot garden, SproutGrowthState live) {
    unawaited(
      showDialog<void>(
        context: context,
        useRootNavigator: true,
        barrierColor: Colors.black.withValues(alpha: 0.45),
        builder: (ctx) => _SproutShareCardDialog(
          garden: garden,
          liveGrowth: live,
        ),
      ),
    );
  }

  void _handleMobileBack() {
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).maybePop();
      return;
    }
    try {
      context.go('/home');
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    return ShellFreezeConsumer(builder: _buildContent);
  }

  Widget _buildContent(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final wide = isWideLayout(context);
    final gardenAsync = ref.watch(sproutGardenProvider);
    final liveStats = ref.watch(
      statusRepositoryProvider.select((snap) {
        var confirm = 0;
        var working = 0;
        var done = 0;
        for (final s in snap.sessions) {
          if (!s.isRoot) continue;
          switch (s.state.name) {
            case 'confirm':
              confirm++;
            case 'working':
              working++;
            case 'done':
              done++;
          }
        }
        return (
          connected: snap.connected,
          confirm: confirm,
          working: working,
          done: done,
        );
      }),
    );
    final todayMetrics =
        ref.watch(todayOverviewUsageProvider).valueOrNull?.summary.metrics;

    final liveConfirm = liveStats.confirm;
    final liveWorking = liveStats.working;
    final liveDone = liveStats.done;
    final status = (connected: liveStats.connected);

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: '轻芽温室',
            maxWidth: 1220,
            leading: !widget.managedByShell
                ? QingyaHeaderIconButton(
                    icon: Icons.arrow_back_ios_new_rounded,
                    tooltip: '返回',
                    onTap: _handleMobileBack,
                  )
                : null,
            actions: [
              if (gardenAsync.hasValue)
                QingyaHeaderIconButton(
                  icon: Icons.ios_share_rounded,
                  tooltip: '生成温室标本卡',
                  onTap: () {
                    final g = gardenAsync.value!;
                    final live = _mergeLiveGrowth(
                      g,
                      connected: status.connected,
                      confirmCount: liveConfirm,
                      workingCount: liveWorking,
                      doneCount: liveDone,
                      todayTokens: todayMetrics?.realUsage,
                      todayEvents: todayMetrics?.eventCount ?? 0,
                    );
                    _openShareCard(g, live);
                  },
                ),
              QingyaHeaderIconButton(
                icon: Icons.refresh_rounded,
                tooltip: '刷新温室',
                loading: gardenAsync.isLoading,
                onTap: _refresh,
              ),
            ],
          ),
          Expanded(
            child: QingyaFadeSwitcher(
              child: gardenAsync.when(
                loading: () => const KeyedSubtree(
                  key: ValueKey('sprout-loading'),
                  child: QingyaSproutGardenSkeleton(),
                ),
                error: (err, _) => KeyedSubtree(
                  key: const ValueKey('sprout-error'),
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.cloud_off_rounded,
                            size: 36,
                            color: c.textTertiary,
                          ),
                          const SizedBox(height: 10),
                          Text(
                            '暂时无法读取温室记录',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              color: c.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '$err',
                            textAlign: TextAlign.center,
                            style:
                                TextStyle(fontSize: 12, color: c.textSecondary),
                          ),
                          const SizedBox(height: 14),
                          FilledButton.tonal(
                            onPressed: _refresh,
                            child: const Text('重试'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                data: (garden) {
                final live = _mergeLiveGrowth(
                  garden,
                  connected: status.connected,
                  confirmCount: liveConfirm,
                  workingCount: liveWorking,
                  doneCount: liveDone,
                  todayTokens: todayMetrics?.realUsage,
                  todayEvents: todayMetrics?.eventCount ?? 0,
                );
                final months = _monthsFrom(garden.days);
                final activeMonth = _selectedMonth != null &&
                        months.any(
                          (m) =>
                              m.year == _selectedMonth!.year &&
                              m.month == _selectedMonth!.month,
                        )
                    ? _selectedMonth!
                    : months.last;

                Widget buildScrollContent(double availW) {
                  final splitDesktop = availW >= 880;
                  final horizontalPad = splitDesktop
                      ? 24.0
                      : (availW >= 600 ? 20.0 : 16.0);
                  final bodyW = math.max(240.0, availW - horizontalPad * 2);
                  final leftColW = splitDesktop ? (bodyW - 16) * 11 / 24 : bodyW;
                  final rightColW =
                      splitDesktop ? (bodyW - 16) * 13 / 24 : bodyW;

                  return ListView(
                    padding: EdgeInsets.fromLTRB(
                      horizontalPad,
                      16,
                      horizontalPad,
                      wide ? 32 : 40,
                    ),
                    children: [
                      if (splitDesktop) ...[
                        IntrinsicHeight(
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Expanded(
                                flex: 11,
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    _buildHeroStageCard(
                                      context,
                                      garden,
                                      live,
                                      innerWidth: leftColW - 36,
                                    ),
                                    const SizedBox(height: 14),
                                    Expanded(
                                      child: _buildShowcaseShelfCard(
                                        context,
                                        garden,
                                        innerWidth: leftColW - 36,
                                        stretchHeight: true,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 16),
                              Expanded(
                                flex: 13,
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    _buildSummaryCard(
                                      context,
                                      garden,
                                      innerWidth: rightColW - 32,
                                    ),
                                    const SizedBox(height: 14),
                                    _buildCalendarCard(
                                      context,
                                      garden,
                                      months,
                                      activeMonth,
                                      compactCells: false,
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ] else ...[
                        _buildHeroStageCard(
                          context,
                          garden,
                          live,
                          innerWidth: bodyW - 36,
                        ),
                        const SizedBox(height: 14),
                        _buildShowcaseShelfCard(
                          context,
                          garden,
                          innerWidth: bodyW - 36,
                        ),
                        const SizedBox(height: 14),
                        _buildSummaryCard(
                          context,
                          garden,
                          innerWidth: bodyW - 32,
                        ),
                        const SizedBox(height: 14),
                        _buildCalendarCard(
                          context,
                          garden,
                          months,
                          activeMonth,
                          compactCells: availW < 520,
                        ),
                      ],
                      const SizedBox(height: 20),
                      _buildCollectionSection(context, garden),
                    ],
                  );
                }

                final constrained = Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 1200),
                    child: LayoutBuilder(
                      builder: (ctx, box) => buildScrollContent(box.maxWidth),
                    ),
                  ),
                );

                return KeyedSubtree(
                  key: const ValueKey('sprout-data'),
                  child: wide
                      ? constrained
                      : QingyaRefreshIndicator(
                          onRefresh: _refresh,
                          child: constrained,
                        ),
                );
              },
            ),
            ),
          ),
        ],
      ),
    );
  }

  SproutGrowthState _mergeLiveGrowth(
    SproutGardenSnapshot garden, {
    required bool connected,
    required int confirmCount,
    required int workingCount,
    required int doneCount,
    int? todayTokens,
    int todayEvents = 0,
  }) {
    final todaySpec = garden.todaySpecimen;
    final drawnVariety =
        garden.lottery.todayVariety ?? todaySpec?.variety;
    final drawnToday =
        garden.lottery.drawnToday || (todaySpec?.isBloom == true && drawnVariety != null);
    var live = SproutGrowthState.compute(
      connected: connected,
      confirmCount: confirmCount,
      workingCount: workingCount,
      doneCount: doneCount,
      todayTokens: todayTokens ?? todaySpec?.realUsage,
      todayEvents: todayEvents > (todaySpec?.eventCount ?? 0)
          ? todayEvents
          : (todaySpec?.eventCount ?? 0),
      variety: drawnToday ? drawnVariety : null,
      equippedPot: garden.profile.equippedPot,
    );
    if (todaySpec != null && todaySpec.score > live.score) {
      final st = SproutStage.fromScore(todaySpec.score);
      final next = st.nextThreshold;
      final progress = next == null
          ? 1.0
          : ((todaySpec.score - st.minScore) /
                  (next - st.minScore).clamp(1, 1000000))
              .clamp(0.0, 1.0);
      live = live.copyWith(
        stage: st,
        score: todaySpec.score,
        stageProgress: progress,
        variety: drawnToday && st == SproutStage.bloom ? drawnVariety : null,
        clearVariety: !drawnToday,
      );
    }
    // 今日已满 260 分但尚未抽花前，保持满叶待抽形态，不提前渲染默认品种花朵
    if (!drawnToday && live.stage == SproutStage.bloom) {
      live = live.copyWith(
        stage: SproutStage.flourish,
        stageProgress: 1.0,
        clearVariety: true,
      );
    } else if (drawnToday && drawnVariety != null) {
      live = live.copyWith(
        stage: SproutStage.bloom,
        stageProgress: 1.0,
        variety: drawnVariety,
      );
    }
    return live;
  }

  /// 今日主舞台：每日抽花 + 10 抽典藏保底，扁平通透无冗余信息。
  Widget _buildHeroStageCard(
    BuildContext context,
    SproutGardenSnapshot garden,
    SproutGrowthState live, {
    required double innerWidth,
    bool stretchHeight = false,
  }) {
    final c = context.qingya;
    final summary = garden.summary;
    final lottery = garden.lottery;
    final todaySpec = garden.todaySpecimen;
    final effectiveScore = math.max(live.score, todaySpec?.score ?? 0);
    final drawnVariety = lottery.todayVariety ?? todaySpec?.variety;
    final drawnToday =
        lottery.drawnToday || (todaySpec?.isBloom == true && drawnVariety != null);
    final canDrawNow =
        !drawnToday && (lottery.canDrawToday || effectiveScore >= 260);
    final isPityToday = lottery.todayIsPity || (todaySpec?.isPity == true);

    final whisper = canDrawNow
        ? (lottery.remainingToPity <= 1
            ? '今日养分已满，本次触发典藏保底，必出传说「鎏金繁花」。'
            : '今日养分已满，抽取一株随机水彩花朵收入温室。')
        : sproutWhisperText(
            live,
            tapIndex: _tapCount,
            cacheHitRate: todaySpec?.cacheHitRate,
            streak: summary.currentStreak,
          );
    final isHarvestedToday = todaySpec?.isHarvested == true ||
        (_newlyStampedDay != null && _newlyStampedDay == garden.today);

    final accent = live.mood == SproutMood.confirm
        ? c.confirm
        : ((canDrawNow || drawnToday) ? c.working : c.done);
    final accentSoft = live.mood == SproutMood.confirm
        ? c.confirmSoft
        : ((canDrawNow || drawnToday) ? c.workingSoft : c.doneSoft);

    Widget buildPedestal(double boxSize, double plantSize) {
      return QingyaTapScale(
        pressedScale: 0.94,
        onTap: canDrawNow ? _handleDrawToday : _triggerPlantBounce,
        child: Container(
          width: boxSize,
          height: boxSize,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(QingyaRadius.lg),
            gradient: RadialGradient(
              center: const Alignment(0, -0.15),
              radius: 0.9,
              colors: [
                accentSoft.withValues(alpha: c.isDark ? 0.44 : 0.74),
                c.surfaceSubtle.withValues(alpha: c.isDark ? 0.36 : 0.55),
              ],
            ),
            border: Border.all(
              color: accent.withValues(alpha: c.isDark ? 0.30 : 0.22),
            ),
          ),
          child: Stack(
            alignment: Alignment.center,
            children: [
              Positioned(
                bottom: boxSize * 0.13,
                child: Container(
                  width: plantSize * 0.44,
                  height: 6,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(QingyaRadius.pill),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(
                          alpha: c.isDark ? 0.32 : 0.12,
                        ),
                        blurRadius: 8,
                        spreadRadius: 1,
                      ),
                    ],
                  ),
                ),
              ),
              AnimatedBuilder(
                animation: _plantBounceCtrl,
                builder: (context, child) {
                  final t = _plantBounceCtrl.value;
                  double scale = 1.0;
                  double tilt = 0.0;
                  if (t > 0 && t < 1) {
                    final wave = math.sin(t * math.pi);
                    scale = 1.0 + 0.07 * math.sin(t * 2 * math.pi) * wave;
                    tilt = 0.05 * math.sin(t * 3 * math.pi) * wave;
                  }
                  return Transform.scale(
                    scale: scale,
                    child: Transform.rotate(
                      angle: tilt,
                      alignment: const Alignment(0, 0.65),
                      child: child,
                    ),
                  );
                },
                child: canDrawNow
                    ? QingyaPropArt(
                        prop: SproutPropKind.mysterySeed,
                        size: plantSize * 0.80,
                      )
                    : QingyaPottedSprout(
                        stage: live.stage,
                        variety: live.variety,
                        pot: garden.profile.equippedPot,
                        mood: live.mood,
                        size: plantSize,
                        glowStrength: 0.48,
                      ),
              ),
              if (garden.profile.featuredBadge != null)
                Positioned(
                  top: 6,
                  right: 6,
                  child: Tooltip(
                    message: garden.profile.featuredBadge!.labelZh,
                    child: QingyaMilestoneBadgeArt(
                      badge: garden.profile.featuredBadge!,
                      size: 22,
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
    }

    final heroTitle = canDrawNow
        ? '今日花朵待抽取'
        : (drawnToday && drawnVariety != null
            ? drawnVariety.labelZh
            : live.displayTitle);

    Widget buildHeaderAndPoem({required bool compact}) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 5,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                heroTitle,
                style: TextStyle(
                  fontSize: compact ? 18 : 20,
                  fontWeight: FontWeight.w700,
                  color: c.textPrimary,
                  letterSpacing: -0.3,
                ),
              ),
              _SmallTagPill(
                text: summary.treeTitle,
                color: c.textSecondary,
                softColor: c.surfaceSubtle,
              ),
              if (canDrawNow)
                _SmallTagPill(
                  text: '可抽花',
                  color: c.working,
                  softColor: c.workingSoft,
                ),
              if (drawnToday && drawnVariety != null)
                _SmallTagPill(
                  text: drawnVariety.rarity.labelZh,
                  color: _rarityColor(c, drawnVariety.rarity),
                  softColor: _rarityColor(c, drawnVariety.rarity)
                      .withValues(alpha: 0.13),
                ),
              if (drawnToday && isPityToday)
                _SmallTagPill(
                  text: '典藏保底',
                  color: c.working,
                  softColor: c.workingSoft,
                ),
              if (isHarvestedToday && drawnToday)
                AnimatedBuilder(
                  animation: _sealStampCtrl,
                  builder: (context, child) {
                    final raw = _sealStampCtrl.value.clamp(0.0, 1.0);
                    final s = 1.0 + 0.24 * math.sin(raw * math.pi);
                    return Transform.scale(scale: s, child: child);
                  },
                  child: _SmallTagPill(
                    text: '已收录',
                    color: c.done,
                    softColor: c.doneSoft,
                  ),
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
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: accent,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Text(
                    live.mood.labelZh,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: c.textSecondary,
                    ),
                  ),
                ],
              ),
              Text(
                garden.profile.equippedPot.labelZh,
                style: TextStyle(fontSize: 12, color: c.textTertiary),
              ),
              if (canDrawNow || drawnToday)
                Text(
                  '今日 $effectiveScore 分',
                  style: TextStyle(
                    fontSize: 12,
                    color: c.textTertiary,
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
          const SizedBox(height: 7),
          GestureDetector(
            onTap: _triggerPlantBounce,
            behavior: HitTestBehavior.opaque,
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 200),
              child: Align(
                key: ValueKey(whisper),
                alignment: Alignment.centerLeft,
                child: Text(
                  whisper,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.45,
                    color: c.textSecondary,
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    }

    Widget buildActionRow() {
      return Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          if (canDrawNow)
            FilledButton.icon(
              onPressed: _drawingToday ? null : _handleDrawToday,
              icon: const Icon(Icons.auto_awesome_rounded, size: 15),
              label: Text(_drawingToday ? '抽取中…' : '抽取今日花朵'),
              style: FilledButton.styleFrom(
                minimumSize: const Size(0, 34),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                textStyle: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          if (todaySpec != null && drawnToday && !isHarvestedToday)
            FilledButton.tonalIcon(
              onPressed: () => _handleHarvestDay(todaySpec.day, isToday: true),
              icon: const Icon(Icons.bookmark_add_outlined, size: 15),
              label: const Text('收录标本'),
              style: FilledButton.styleFrom(
                minimumSize: const Size(0, 32),
                padding: const EdgeInsets.symmetric(horizontal: 11),
                textStyle: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          if (todaySpec != null && drawnToday)
            OutlinedButton.icon(
              onPressed: () =>
                  _handleTogglePin(todaySpec.day, !todaySpec.isPinned),
              icon: Icon(
                todaySpec.isPinned
                    ? Icons.push_pin_rounded
                    : Icons.push_pin_outlined,
                size: 14,
                color: todaySpec.isPinned ? c.working : c.textSecondary,
              ),
              label: Text(todaySpec.isPinned ? '已置顶' : '置顶'),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(0, 32),
                padding: const EdgeInsets.symmetric(horizontal: 11),
                side: BorderSide(
                  color: todaySpec.isPinned
                      ? c.working.withValues(alpha: 0.45)
                      : c.hairline,
                ),
                textStyle: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          if (todaySpec != null)
            OutlinedButton.icon(
              onPressed: () => _openDayDetail(
                todaySpec,
                garden.profile.equippedPot,
                isToday: true,
              ),
              icon: const Icon(Icons.edit_note_rounded, size: 15),
              label: Text(todaySpec.note.isEmpty ? '写手记' : '手记'),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(0, 32),
                padding: const EdgeInsets.symmetric(horizontal: 11),
                side: BorderSide(color: c.hairline),
                textStyle: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
        ],
      );
    }

    Widget buildFlatProgressSection() {
      final pityTarget =
          lottery.pityTarget > 0 ? lottery.pityTarget : kSproutLotteryPityTarget;
      final pityCount = lottery.pityCount.clamp(0, pityTarget);
      final remToPity = (pityTarget - pityCount).clamp(1, pityTarget);
      final pityRatio = (pityCount / pityTarget).clamp(0.0, 1.0);
      final pityHint = canDrawNow && remToPity <= 1
          ? '本次必出鎏金繁花'
          : (remToPity <= 1
              ? '下次必出鎏金繁花'
              : '再抽 $remToPity 次必出鎏金繁花');

      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!canDrawNow && !drawnToday) ...[
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 4,
              children: [
                Text(
                  '今日成长 $effectiveScore / 260 分',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
                Text(
                  '还差 ${(260 - effectiveScore).clamp(1, 260)} 分可抽花',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 7),
            ClipRRect(
              borderRadius: BorderRadius.circular(QingyaRadius.pill),
              child: TweenAnimationBuilder<double>(
                tween: Tween<double>(
                  end: (effectiveScore / 260.0).clamp(0.0, 1.0),
                ),
                duration: const Duration(milliseconds: 320),
                curve: Curves.easeOutCubic,
                builder: (context, val, _) => LinearProgressIndicator(
                  value: val,
                  minHeight: 5,
                  color: c.done,
                  backgroundColor: c.surfaceSubtle,
                ),
              ),
            ),
            const SizedBox(height: 12),
          ],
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
                    Icons.auto_awesome_rounded,
                    size: 13.5,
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
                  fontSize: 11.5,
                  color: remToPity <= 1 ? c.working : c.textTertiary,
                  fontWeight:
                      remToPity <= 1 ? FontWeight.w600 : FontWeight.w400,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ],
          ),
          const SizedBox(height: 7),
          ClipRRect(
            borderRadius: BorderRadius.circular(QingyaRadius.pill),
            child: TweenAnimationBuilder<double>(
              tween: Tween<double>(end: pityRatio),
              duration: const Duration(milliseconds: 320),
              curve: Curves.easeOutCubic,
              builder: (context, val, _) => LinearProgressIndicator(
                value: val,
                minHeight: 5,
                color: c.working,
                backgroundColor: c.surfaceSubtle,
              ),
            ),
          ),
        ],
      );
    }

    final cardW = math.max(200.0, innerWidth);
    final compactMobile = cardW < 420;

    return DashboardCard(
      padding: const EdgeInsets.all(18),
      expandChild: stretchHeight,
      child: compactMobile
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    buildPedestal(88, 74),
                    const SizedBox(width: 14),
                    Expanded(child: buildHeaderAndPoem(compact: true)),
                  ],
                ),
                const SizedBox(height: 12),
                buildActionRow(),
                const SizedBox(height: 14),
                Divider(height: 1, color: c.divider),
                const SizedBox(height: 13),
                buildFlatProgressSection(),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisAlignment: stretchHeight
                  ? MainAxisAlignment.spaceBetween
                  : MainAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    buildPedestal(114, 96),
                    const SizedBox(width: 18),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          buildHeaderAndPoem(compact: false),
                          const SizedBox(height: 12),
                          buildActionRow(),
                        ],
                      ),
                    ),
                  ],
                ),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox(height: 16),
                    Divider(height: 1, color: c.divider),
                    const SizedBox(height: 14),
                    buildFlatProgressSection(),
                  ],
                ),
              ],
            ),
    );
  }

  /// 精选花架：整条连续温润隔板承托高光盆栽，无说明书式杂音文案。
  Widget _buildShowcaseShelfCard(
    BuildContext context,
    SproutGardenSnapshot garden, {
    required double innerWidth,
    bool stretchHeight = false,
  }) {
    final c = context.qingya;
    final shelf = garden.showcaseSpecimens;
    final pot = garden.profile.equippedPot;

    final plankFill = c.isDark
        ? const Color(0xFF312A23)
        : const Color(0xFFE5DAC8);
    final plankRim = c.isDark
        ? const Color(0xFF473C31)
        : const Color(0xFFD3C3AA);

    Widget buildShelfBody() {
      if (shelf.isEmpty) {
        return Container(
          padding: const EdgeInsets.symmetric(vertical: 18, horizontal: 16),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.35 : 0.55),
            borderRadius: BorderRadius.circular(QingyaRadius.md),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Opacity(
                opacity: 0.72,
                child: QingyaPropArt(
                  prop: SproutPropKind.mysterySeed,
                  size: 42,
                ),
              ),
              const SizedBox(height: 8),
              Container(
                height: 5,
                width: 140,
                decoration: BoxDecoration(
                  color: plankFill,
                  borderRadius: BorderRadius.circular(QingyaRadius.pill),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '抽取第一株花朵后自动陈列于此',
                style: TextStyle(fontSize: 12, color: c.textTertiary),
              ),
            ],
          ),
        );
      }
      return Builder(
              builder: (context) {
                final availW = math.max(200.0, innerWidth);
                const hPad = 16.0;
                const minSlotW = 82.0;
                final innerAvailW = math.max(0.0, availW - hPad);
                final fitsAll = innerAvailW >= shelf.length * minSlotW;
                // 窄屏不足放满 5 盆时，按恰好完整呈现 3 盆计算宽度并带柔和右侧渐隐，避免文字被硬切半字。
                final mobileVisibleCols = math.min(shelf.length, 3);
                final slotW = fitsAll
                    ? (innerAvailW / math.max(shelf.length, 3))
                        .clamp(78.0, 132.0)
                    : (mobileVisibleCols > 0
                        ? (innerAvailW / mobileVisibleCols).clamp(76.0, 108.0)
                        : 88.0);
                final totalRowW = fitsAll
                    ? availW
                    : math.max(availW, shelf.length * slotW + hPad);

                Widget buildPotItem(SproutDaySpecimen spec) {
                  final tip = [
                    spec.day,
                    spec.displayName,
                    if (spec.topProject.isNotEmpty) spec.topProject,
                    '${spec.score} 分',
                  ].join(' · ');

                  final inner = Tooltip(
                    message: tip,
                    child: QingyaTapScale(
                      pressedScale: 0.94,
                      onTap: () => _openDayDetail(
                        spec,
                        pot,
                        isToday: spec.day == garden.today,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox(
                            height: 14,
                            child: spec.isPinned
                                ? Icon(
                                    Icons.push_pin_rounded,
                                    size: 11,
                                    color: c.working,
                                  )
                                : null,
                          ),
                          Stack(
                            alignment: Alignment.bottomCenter,
                            children: [
                              Container(
                                width: 30,
                                height: 5,
                                margin: const EdgeInsets.only(bottom: 1),
                                decoration: BoxDecoration(
                                  color: Colors.black.withValues(
                                    alpha: c.isDark ? 0.32 : 0.10,
                                  ),
                                  borderRadius: BorderRadius.circular(
                                    QingyaRadius.pill,
                                  ),
                                ),
                              ),
                              QingyaPottedSprout(
                                stage: spec.stage,
                                variety: spec.variety,
                                pot: pot,
                                mood: SproutMood.done,
                                size: 58,
                                glowStrength: spec.isRecord ? 0.42 : 0.24,
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  );
                  return fitsAll
                      ? Expanded(child: inner)
                      : SizedBox(width: slotW, child: inner);
                }

                Widget buildLabelItem(SproutDaySpecimen spec) {
                  final shortDay = spec.day.length >= 10
                      ? spec.day.substring(5)
                      : spec.day;
                  final inner = GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _openDayDetail(
                      spec,
                      pot,
                      isToday: spec.day == garden.today,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 3),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            shortDay,
                            maxLines: 1,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: c.textSecondary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                          const SizedBox(height: 1),
                          Text(
                            spec.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 10.5,
                              color: c.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                  return fitsAll
                      ? Expanded(child: inner)
                      : SizedBox(width: slotW, child: inner);
                }

                final shelfUnit = Container(
                  width: fitsAll ? null : totalRowW,
                  padding: const EdgeInsets.fromLTRB(8, 6, 8, 10),
                  decoration: BoxDecoration(
                    color: c.surfaceSubtle.withValues(
                      alpha: c.isDark ? 0.32 : 0.48,
                    ),
                    borderRadius: BorderRadius.circular(QingyaRadius.md),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        mainAxisAlignment: fitsAll
                            ? MainAxisAlignment.spaceEvenly
                            : MainAxisAlignment.start,
                        children: [
                          for (final sp in shelf) buildPotItem(sp),
                        ],
                      ),
                      // 整条连续木质花架隔板
                      Container(
                        height: 6,
                        margin: const EdgeInsets.symmetric(horizontal: 6),
                        decoration: BoxDecoration(
                          color: plankFill,
                          borderRadius:
                              BorderRadius.circular(QingyaRadius.pill),
                          border: Border.all(color: plankRim, width: 0.7),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(
                                alpha: c.isDark ? 0.25 : 0.06,
                              ),
                              blurRadius: 4,
                              offset: const Offset(0, 2),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 7),
                      Row(
                        mainAxisAlignment: fitsAll
                            ? MainAxisAlignment.spaceEvenly
                            : MainAxisAlignment.start,
                        children: [
                          for (final sp in shelf) buildLabelItem(sp),
                        ],
                      ),
                    ],
                  ),
                );

                if (fitsAll) return shelfUnit;
                return ShaderMask(
                  shaderCallback: (rect) => const LinearGradient(
                    begin: Alignment.centerLeft,
                    end: Alignment.centerRight,
                    stops: [0.0, 0.88, 1.0],
                    colors: [Colors.white, Colors.white, Colors.transparent],
                  ).createShader(rect),
                  blendMode: BlendMode.dstIn,
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: shelfUnit,
                  ),
                );
              },
            );
    }

    return DashboardCard(
      padding: const EdgeInsets.fromLTRB(18, 15, 18, 15),
      expandChild: stretchHeight,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.yard_outlined, size: 17, color: c.textSecondary),
              const SizedBox(width: 7),
              Text(
                '精选花架',
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w600,
                  color: c.textPrimary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (stretchHeight)
            Expanded(child: Center(child: buildShelfBody()))
          else
            buildShelfBody(),
        ],
      ),
    );
  }

  /// 长期沉淀统计：4 项互不重复的核心指标 + 树龄进阶条。
  Widget _buildSummaryCard(
    BuildContext context,
    SproutGardenSnapshot garden, {
    required double innerWidth,
  }) {
    final c = context.qingya;
    final summary = garden.summary;

    final cells = [
      (
        label: '累计绽放',
        value: '${summary.totalBlooms} 朵',
        sub: null,
      ),
      (
        label: '连续活跃',
        value: '${summary.currentStreak} 天',
        sub: summary.longestStreak > summary.currentStreak
            ? '最长 ${summary.longestStreak} 天'
            : null,
      ),
      (
        label: '单日最高',
        value: '${summary.bestDayScore} 分',
        sub: summary.bestDay.length >= 10
            ? summary.bestDay.substring(5)
            : null,
      ),
      (
        label: '活跃天数',
        value: '${summary.totalActiveDays} 天',
        sub: null,
      ),
    ];

    final fourInRow = innerWidth >= 420;
    return DashboardCard(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 15),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (fourInRow)
            IntrinsicHeight(
              child: Row(
                children: [
                  for (var i = 0; i < cells.length; i++) ...[
                    if (i > 0) Container(width: 1, color: c.divider),
                    Expanded(
                      child: _StatTile(
                        label: cells[i].label,
                        value: cells[i].value,
                        sub: cells[i].sub,
                      ),
                    ),
                  ],
                ],
              ),
            )
          else
            Column(
              children: [
                IntrinsicHeight(
                  child: Row(
                    children: [
                      Expanded(
                        child: _StatTile(
                          label: cells[0].label,
                          value: cells[0].value,
                          sub: cells[0].sub,
                        ),
                      ),
                      Container(width: 1, color: c.divider),
                      Expanded(
                        child: _StatTile(
                          label: cells[1].label,
                          value: cells[1].value,
                          sub: cells[1].sub,
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  child: Divider(height: 1, color: c.divider),
                ),
                IntrinsicHeight(
                  child: Row(
                    children: [
                      Expanded(
                        child: _StatTile(
                          label: cells[2].label,
                          value: cells[2].value,
                          sub: cells[2].sub,
                        ),
                      ),
                      Container(width: 1, color: c.divider),
                      Expanded(
                        child: _StatTile(
                          label: cells[3].label,
                          value: cells[3].value,
                          sub: cells[3].sub,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          if (summary.nextLevelBlooms > 0) ...[
            const SizedBox(height: 13),
            Divider(height: 1, color: c.divider),
            const SizedBox(height: 11),
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 4,
              children: [
                Text(
                  '${summary.treeTitle} · 距下一阶还差 ${(summary.nextLevelBlooms - summary.totalBlooms).clamp(0, 999)} 朵',
                  style: TextStyle(fontSize: 11.5, color: c.textSecondary),
                ),
                Text(
                  '${summary.totalBlooms} / ${summary.nextLevelBlooms}',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(QingyaRadius.pill),
              child: LinearProgressIndicator(
                value: summary.treeProgress,
                minHeight: 4,
                color: c.primary,
                backgroundColor: c.surfaceSubtle,
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 无框轻盈花圃日历：去掉空白日期繁重线框与饱和绿块，用柔和浅底衬托手绘嫩芽。
  Widget _buildCalendarCard(
    BuildContext context,
    SproutGardenSnapshot garden,
    List<DateTime> months,
    DateTime activeMonth, {
    required bool compactCells,
  }) {
    final c = context.qingya;
    final monthIdx = months.indexWhere(
      (m) => m.year == activeMonth.year && m.month == activeMonth.month,
    );
    final byDay = {for (final d in garden.days) d.day: d};
    final firstWeekday = activeMonth.weekday;
    final daysInMonth =
        DateUtils.getDaysInMonth(activeMonth.year, activeMonth.month);
    final leadingBlanks = firstWeekday - 1;
    final totalCells = ((leadingBlanks + daysInMonth + 6) ~/ 7) * 7;

    int monthBlooms = 0;
    for (var dayNum = 1; dayNum <= daysInMonth; dayNum++) {
      final key =
          '${activeMonth.year.toString().padLeft(4, '0')}-${activeMonth.month.toString().padLeft(2, '0')}-${dayNum.toString().padLeft(2, '0')}';
      if (byDay[key]?.isBloom == true) monthBlooms++;
    }

    const weekLabels = ['一', '二', '三', '四', '五', '六', '日'];
    final cellHeight = compactCells ? 42.0 : 43.0;
    final rowCount = totalCells ~/ 7;
    final gap = compactCells ? 4.0 : 5.0;

    Widget buildDayCell(int idx) {
      final dayNum = idx - leadingBlanks + 1;
      if (dayNum < 1 || dayNum > daysInMonth) {
        return const SizedBox.shrink();
      }
      final key =
          '${activeMonth.year.toString().padLeft(4, '0')}-${activeMonth.month.toString().padLeft(2, '0')}-${dayNum.toString().padLeft(2, '0')}';
      final spec = byDay[key];
      final isToday = key == garden.today;
      final hasActivity = spec != null && spec.score > 0;
      final isBloom = spec?.isBloom == true;
      final isDrawPending = spec?.drawPending == true;

      final bg = isBloom
          ? c.done.withValues(alpha: c.isDark ? 0.14 : 0.08)
          : isDrawPending
              ? c.working.withValues(alpha: c.isDark ? 0.14 : 0.09)
              : hasActivity
                  ? c.surfaceSubtle.withValues(alpha: c.isDark ? 0.65 : 0.8)
                  : Colors.transparent;

      return Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          onTap: spec == null
              ? null
              : () => _openDayDetail(
                    spec,
                    garden.profile.equippedPot,
                    isToday: isToday,
                  ),
          child: Container(
            height: cellHeight,
            padding: const EdgeInsets.fromLTRB(4, 2.5, 4, 2),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              border: isToday
                  ? Border.all(
                      color: c.primary.withValues(alpha: 0.75),
                      width: 1.2,
                    )
                  : null,
            ),
            child: hasActivity
                ? Column(
                    children: [
                      Row(
                        children: [
                          Text(
                            '$dayNum',
                            style: TextStyle(
                              fontSize: 9.5,
                              height: 1.0,
                              fontWeight:
                                  isToday ? FontWeight.w700 : FontWeight.w500,
                              color: isToday ? c.primary : c.textSecondary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                          const Spacer(),
                          if (spec.note.isNotEmpty)
                            Container(
                              width: 4,
                              height: 4,
                              decoration: BoxDecoration(
                                color: c.primary,
                                shape: BoxShape.circle,
                              ),
                            ),
                        ],
                      ),
                      Expanded(
                        child: Center(
                          child: isDrawPending
                              ? QingyaPropArt(
                                  prop: SproutPropKind.mysterySeed,
                                  size: compactCells ? 20 : 22,
                                )
                              : QingyaPlantArt(
                                  stage: spec.stage,
                                  variety: spec.variety,
                                  mood: isBloom
                                      ? SproutMood.done
                                      : SproutMood.idle,
                                  size: compactCells ? 21 : 23,
                                  glowStrength: isBloom ? 0.30 : 0.08,
                                ),
                        ),
                      ),
                    ],
                  )
                : Center(
                    child: Text(
                      '$dayNum',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight:
                            isToday ? FontWeight.w700 : FontWeight.w400,
                        color: isToday
                            ? c.primary
                            : c.textTertiary.withValues(alpha: 0.65),
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ),
          ),
        ),
      );
    }

    return DashboardCard(
      padding: EdgeInsets.fromLTRB(
        compactCells ? 14 : 18,
        14,
        compactCells ? 14 : 18,
        14,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 6,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.calendar_today_outlined,
                    size: 15,
                    color: c.textSecondary,
                  ),
                  const SizedBox(width: 7),
                  Text(
                    '花圃日历',
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w600,
                      color: c.textPrimary,
                    ),
                  ),
                  if (monthBlooms > 0) ...[
                    const SizedBox(width: 8),
                    _SmallTagPill(
                      text: '$monthBlooms 朵',
                      color: c.done,
                      softColor: c.doneSoft,
                    ),
                  ],
                ],
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 28,
                    height: 28,
                    child: IconButton(
                      padding: EdgeInsets.zero,
                      onPressed: monthIdx > 0
                          ? () => setState(
                                () => _selectedMonth = months[monthIdx - 1],
                              )
                          : null,
                      icon: const Icon(Icons.chevron_left_rounded, size: 18),
                      tooltip: '上个月',
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Text(
                      '${activeMonth.year}.${activeMonth.month.toString().padLeft(2, '0')}',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 28,
                    height: 28,
                    child: IconButton(
                      padding: EdgeInsets.zero,
                      onPressed:
                          monthIdx >= 0 && monthIdx < months.length - 1
                              ? () => setState(
                                    () => _selectedMonth = months[monthIdx + 1],
                                  )
                              : null,
                      icon: const Icon(Icons.chevron_right_rounded, size: 18),
                      tooltip: '下个月',
                    ),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              for (final w in weekLabels)
                Expanded(
                  child: Center(
                    child: Text(
                      w,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        color: c.textTertiary,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var r = 0; r < rowCount; r++) ...[
                if (r > 0) SizedBox(height: gap),
                Row(
                  children: [
                    for (var col = 0; col < 7; col++) ...[
                      if (col > 0) SizedBox(width: gap),
                      Expanded(child: buildDayCell(r * 7 + col)),
                    ],
                  ],
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  /// 温室典藏馆：统一线性图标 + 平滑分段切换 + 自适应卡片网格。
  Widget _buildCollectionSection(
    BuildContext context,
    SproutGardenSnapshot garden,
  ) {
    final c = context.qingya;
    final options = <(int, String)>[
      (0, '品种图鉴 (${garden.unlockedVarietyCount}/${SproutVariety.values.length})'),
      (1, '里程碑徽章 (${garden.unlockedBadgeCount}/${SproutBadgeKind.values.length})'),
      (2, '花器装扮 (${garden.pots.where((p) => p.unlocked).length}/${SproutPot.values.length})'),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 12,
          runSpacing: 10,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.collections_bookmark_outlined,
                  size: 17,
                  color: c.textSecondary,
                ),
                const SizedBox(width: 7),
                Text(
                  '温室典藏',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
              ],
            ),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: SegmentedToggle<int>(
                value: _collectionTab,
                options: options,
                compact: !isWideLayout(context),
                onChanged: (idx) => setState(() => _collectionTab = idx),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        QingyaFadeSwitcher(
          child: KeyedSubtree(
            key: ValueKey('sprout-collection-$_collectionTab'),
            child: switch (_collectionTab) {
              0 => _buildAlmanacGrid(context, garden),
              1 => _buildBadgesGrid(context, garden),
              _ => _buildPotsGrid(context, garden),
            },
          ),
        ),
      ],
    );
  }

  double _scaledCardHeight(BuildContext context, double baseHeight) {
    final scale = MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 1.4);
    return (baseHeight * (1.0 + (scale - 1.0) * 0.55)).roundToDouble();
  }

  Widget _buildAlmanacGrid(
    BuildContext context,
    SproutGardenSnapshot garden,
  ) {
    final c = context.qingya;
    final extent = _scaledCardHeight(context, 218);

    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: garden.almanac.length,
      gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 295,
        mainAxisExtent: extent,
        crossAxisSpacing: 12,
        mainAxisSpacing: 12,
      ),
      itemBuilder: (context, idx) {
        final item = garden.almanac[idx];
        final v = item.variety;
        final rarityColor = _rarityColor(c, v.rarity);
        return DashboardCard(
          padding: const EdgeInsets.all(14),
          expandChild: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  _SmallTagPill(
                    text: v.rarity.labelZh,
                    color: item.unlocked ? rarityColor : c.textTertiary,
                    softColor: (item.unlocked ? rarityColor : c.textTertiary)
                        .withValues(alpha: 0.12),
                  ),
                  const Spacer(),
                  if (item.unlocked)
                    Text(
                      '×${item.count}',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: c.textTertiary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              Center(
                child: QingyaPlantArt(
                  stage: SproutStage.bloom,
                  variety: v,
                  mood: item.unlocked ? SproutMood.done : SproutMood.offline,
                  size: 58,
                  locked: !item.unlocked,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                v.labelZh,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: item.unlocked ? c.textPrimary : c.textTertiary,
                ),
              ),
              const SizedBox(height: 4),
              Expanded(
                child: Text(
                  item.unlocked ? v.poemZh : v.conditionZh,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 11,
                    height: 1.38,
                    color: c.textTertiary,
                  ),
                ),
              ),
              if (item.unlocked && item.firstDay.isNotEmpty)
                Text(
                  item.firstDay,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 10.5,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildBadgesGrid(
    BuildContext context,
    SproutGardenSnapshot garden,
  ) {
    final c = context.qingya;
    final extent = _scaledCardHeight(context, 214);

    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: garden.badges.length,
      gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 295,
        mainAxisExtent: extent,
        crossAxisSpacing: 12,
        mainAxisSpacing: 12,
      ),
      itemBuilder: (context, idx) {
        final item = garden.badges[idx];
        final b = item.badge;
        return DashboardCard(
          padding: const EdgeInsets.all(14),
          expandChild: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: QingyaMilestoneBadgeArt(
                  badge: b,
                  size: 50,
                  unlocked: item.unlocked,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                b.labelZh,
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: item.unlocked ? c.textPrimary : c.textTertiary,
                ),
              ),
              const SizedBox(height: 4),
              Expanded(
                child: Text(
                  b.conditionZh,
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    height: 1.35,
                    color: c.textTertiary,
                  ),
                ),
              ),
              if (item.unlocked)
                FilledButton.tonal(
                  onPressed: () =>
                      _handleFeatureBadge(item.featured ? null : b),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 30),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    textStyle: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  child: Text(item.featured ? '展示中' : '设为角标'),
                )
              else ...[
                ClipRRect(
                  borderRadius: BorderRadius.circular(QingyaRadius.pill),
                  child: LinearProgressIndicator(
                    value: item.ratio,
                    minHeight: 4,
                    color: c.done,
                    backgroundColor: c.surfaceSubtle,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '${item.progress} / ${item.target}',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 10.5,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildPotsGrid(
    BuildContext context,
    SproutGardenSnapshot garden,
  ) {
    final c = context.qingya;
    final extent = _scaledCardHeight(context, 214);

    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: garden.pots.length,
      gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 295,
        mainAxisExtent: extent,
        crossAxisSpacing: 12,
        mainAxisSpacing: 12,
      ),
      itemBuilder: (context, idx) {
        final item = garden.pots[idx];
        final p = item.pot;
        return DashboardCard(
          padding: const EdgeInsets.all(14),
          expandChild: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: QingyaPotArt(
                  pot: p,
                  size: 56,
                  locked: !item.unlocked,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                p.labelZh,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: item.unlocked ? c.textPrimary : c.textTertiary,
                ),
              ),
              const SizedBox(height: 4),
              Expanded(
                child: Text(
                  p.descriptionZh,
                  textAlign: TextAlign.center,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    height: 1.35,
                    color: c.textTertiary,
                  ),
                ),
              ),
              if (item.equipped)
                FilledButton(
                  onPressed: null,
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 30),
                    textStyle: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  child: const Text('使用中'),
                )
              else if (item.unlocked)
                FilledButton.tonal(
                  onPressed: () => _handleEquipPot(p),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 30),
                    textStyle: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  child: const Text('更换'),
                )
              else
                Text(
                  '${garden.summary.totalBlooms} / ${item.requiredBlooms} 朵解锁',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 11,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Color _rarityColor(QingyaPalette c, SproutRarity rarity) => switch (rarity) {
        SproutRarity.common => c.done,
        SproutRarity.uncommon => c.primary,
        SproutRarity.rare => c.device,
        SproutRarity.legendary => c.working,
      };
}

/// 抽取今日花朵揭晓弹窗：轻盈暗色典藏卡 + 柔和弹性入场。
class _SproutDrawRevealDialog extends StatelessWidget {
  const _SproutDrawRevealDialog({
    required this.result,
    required this.pot,
  });

  final SproutDrawResult result;
  final SproutPot pot;

  @override
  Widget build(BuildContext context) {
    final v = result.variety;
    final isGolden = v == SproutVariety.golden;
    final accent = isGolden
        ? const Color(0xFFFBBF24)
        : const Color(0xFF4AE4A2);

    return Dialog(
      elevation: 0,
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      shape: const RoundedRectangleBorder(side: BorderSide.none),
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 340),
        child: TweenAnimationBuilder<double>(
          tween: Tween<double>(begin: 0.90, end: 1.0),
          duration: const Duration(milliseconds: 340),
          curve: Curves.easeOutBack,
          builder: (context, scale, child) => Transform.scale(
            scale: scale,
            child: child,
          ),
          child: Container(
            padding: const EdgeInsets.fromLTRB(22, 20, 22, 20),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: isGolden
                    ? const [
                        Color(0xFF282012),
                        Color(0xFF171410),
                        Color(0xFF0E0D0B),
                      ]
                    : const [
                        Color(0xFF16241F),
                        Color(0xFF0E1618),
                        Color(0xFF0B1013),
                      ],
              ),
              border: Border.all(color: accent.withValues(alpha: 0.34)),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x73000000),
                  blurRadius: 28,
                  offset: Offset(0, 12),
                ),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  alignment: WrapAlignment.center,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: accent.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(99),
                      ),
                      child: Text(
                        v.rarity.labelZh,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: accent,
                        ),
                      ),
                    ),
                    if (result.isPity)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0x2EFBBF24),
                          borderRadius: BorderRadius.circular(99),
                        ),
                        child: const Text(
                          '典藏保底达成',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFFFDE68A),
                          ),
                        ),
                      ),
                    if (result.isNewVariety)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0x2934D399),
                          borderRadius: BorderRadius.circular(99),
                        ),
                        child: const Text(
                          '新解锁品种',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFFA7F3D0),
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                Container(
                  width: 136,
                  height: 136,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: RadialGradient(
                      colors: [
                        accent.withValues(alpha: 0.24),
                        Colors.transparent,
                      ],
                    ),
                  ),
                  child: QingyaPottedSprout(
                    stage: SproutStage.bloom,
                    variety: v,
                    pot: pot,
                    mood: SproutMood.done,
                    size: 114,
                    glowStrength: 0.62,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  v.labelZh,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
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
                    height: 1.45,
                    color: Color(0xFFD1D5DB),
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  isGolden
                      ? '典藏保底已重置（0 / ${result.pityTarget}）'
                      : '典藏保底进度 ${result.pityCount} / ${result.pityTarget}',
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: Color(0xFF9CA3AF),
                    fontFeatures: kTabularFigures,
                  ),
                ),
                const SizedBox(height: 16),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: () => Navigator.of(context).pop(),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, 38),
                      backgroundColor: accent,
                      foregroundColor: const Color(0xFF0E1512),
                      textStyle: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    child: const Text('收入温室'),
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

/// 单日标本详情与手记弹层。
class _DaySpecimenDetailSheet extends StatefulWidget {
  const _DaySpecimenDetailSheet({
    required this.specimen,
    required this.pot,
    required this.onSaveNote,
    this.onHarvest,
    this.onTogglePin,
  });

  final SproutDaySpecimen specimen;
  final SproutPot pot;
  final Future<void> Function(String text) onSaveNote;
  final Future<void> Function()? onHarvest;
  final Future<void> Function(bool nextPinned)? onTogglePin;

  @override
  State<_DaySpecimenDetailSheet> createState() =>
      _DaySpecimenDetailSheetState();
}

class _DaySpecimenDetailSheetState extends State<_DaySpecimenDetailSheet> {
  late final TextEditingController _noteCtrl;
  late bool _pinned;
  late bool _harvested;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _noteCtrl = TextEditingController(text: widget.specimen.note);
    _pinned = widget.specimen.isPinned;
    _harvested = widget.specimen.isHarvested;
  }

  @override
  void dispose() {
    _noteCtrl.dispose();
    super.dispose();
  }

  Future<void> _submitNote() async {
    setState(() => _saving = true);
    try {
      await widget.onSaveNote(_noteCtrl.text);
      if (mounted) Navigator.of(context).pop();
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final s = widget.specimen;

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 74,
                height: 74,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: s.isBloom
                      ? c.done.withValues(alpha: c.isDark ? 0.14 : 0.08)
                      : c.surfaceSubtle,
                  borderRadius: BorderRadius.circular(QingyaRadius.md),
                ),
                child: s.drawPending
                    ? const QingyaPropArt(
                        prop: SproutPropKind.mysterySeed,
                        size: 54,
                      )
                    : QingyaPottedSprout(
                        stage: s.stage,
                        variety: s.variety,
                        pot: widget.pot,
                        mood: s.isBloom ? SproutMood.done : SproutMood.idle,
                        size: 62,
                      ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          '${s.day} · ${s.displayName}',
                          style: TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w700,
                            color: c.textPrimary,
                          ),
                        ),
                        if (_harvested)
                          _SmallTagPill(
                            text: '已收录',
                            color: c.done,
                            softColor: c.doneSoft,
                          ),
                        if (_pinned)
                          _SmallTagPill(
                            text: '置顶',
                            color: c.working,
                            softColor: c.workingSoft,
                          ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    Text(
                      s.drawPending
                          ? '今日成长分已满 260 分，回到主舞台即可抽取今日花朵。'
                          : (s.variety?.poemZh ?? s.stage.descriptionZh),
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
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            decoration: BoxDecoration(
              color: c.surfaceSubtle,
              borderRadius: BorderRadius.circular(QingyaRadius.md),
            ),
            child: LayoutBuilder(
              builder: (context, box) {
                final stats = [
                  ('成长分', '${s.score}'),
                  ('当日用量', formatTokens(s.realUsage, empty: '0')),
                  ('有效调用', '${s.eventCount} 次'),
                  (
                    '缓存命中',
                    s.cacheHitRate == null
                        ? '—'
                        : '${(s.cacheHitRate! * 100).round()}%',
                  ),
                ];
                if (box.maxWidth < 310) {
                  return Column(
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: _StatTile(
                              label: stats[0].$1,
                              value: stats[0].$2,
                            ),
                          ),
                          Expanded(
                            child: _StatTile(
                              label: stats[1].$1,
                              value: stats[1].$2,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: _StatTile(
                              label: stats[2].$1,
                              value: stats[2].$2,
                            ),
                          ),
                          Expanded(
                            child: _StatTile(
                              label: stats[3].$1,
                              value: stats[3].$2,
                            ),
                          ),
                        ],
                      ),
                    ],
                  );
                }
                return Row(
                  children: [
                    for (final st in stats)
                      Expanded(
                        child: _StatTile(label: st.$1, value: st.$2),
                      ),
                  ],
                );
              },
            ),
          ),
          if (s.topAgent.isNotEmpty ||
              s.topProject.isNotEmpty ||
              s.traits.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                if (s.topProject.isNotEmpty)
                  _SmallTagPill(
                    text: s.topProject,
                    color: c.textSecondary,
                    softColor: c.surfaceSubtle,
                  ),
                if (s.topAgent.isNotEmpty)
                  _SmallTagPill(
                    text: s.topAgent,
                    color: c.primary,
                    softColor: c.primarySoft,
                  ),
                for (final t in s.traits)
                  _SmallTagPill(
                    text: t.labelZh,
                    color: c.done,
                    softColor: c.doneSoft,
                  ),
              ],
            ),
          ],
          const SizedBox(height: 14),
          TextField(
            controller: _noteCtrl,
            maxLength: 140,
            maxLines: 2,
            decoration: InputDecoration(
              labelText: '当日手记',
              hintText: '记一句今天做完的事…',
              filled: true,
              fillColor: c.card,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(QingyaRadius.md),
                borderSide: BorderSide(color: c.hairline),
              ),
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (widget.onHarvest != null && !_harvested)
                    OutlinedButton.icon(
                      onPressed: _saving
                          ? null
                          : () async {
                              setState(() => _saving = true);
                              try {
                                await widget.onHarvest!();
                                if (mounted) {
                                  setState(() => _harvested = true);
                                }
                              } finally {
                                if (mounted) setState(() => _saving = false);
                              }
                            },
                      icon: const Icon(Icons.bookmark_add_outlined, size: 15),
                      label: const Text('收录'),
                    ),
                  if (widget.onTogglePin != null)
                    OutlinedButton.icon(
                      onPressed: _saving
                          ? null
                          : () async {
                              final next = !_pinned;
                              setState(() => _pinned = next);
                              await widget.onTogglePin!(next);
                            },
                      icon: Icon(
                        _pinned
                            ? Icons.push_pin_rounded
                            : Icons.push_pin_outlined,
                        size: 14,
                        color: _pinned ? c.working : null,
                      ),
                      label: Text(_pinned ? '取消置顶' : '置顶花架'),
                    ),
                ],
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextButton(
                    onPressed:
                        _saving ? null : () => Navigator.of(context).pop(),
                    child: const Text('关闭'),
                  ),
                  const SizedBox(width: 6),
                  FilledButton(
                    onPressed: _saving ? null : _submitNote,
                    child: Text(_saving ? '保存中…' : '保存'),
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 温室高光标本分享卡弹窗（无多余外层幽灵框、支持导出高清 PNG 与复制摘要）。
class _SproutShareCardDialog extends StatefulWidget {
  const _SproutShareCardDialog({
    required this.garden,
    required this.liveGrowth,
  });

  final SproutGardenSnapshot garden;
  final SproutGrowthState liveGrowth;

  @override
  State<_SproutShareCardDialog> createState() => _SproutShareCardDialogState();
}

class _SproutShareCardDialogState extends State<_SproutShareCardDialog> {
  final GlobalKey _cardKey = GlobalKey();
  bool _exporting = false;
  String? _statusMsg;
  bool _isError = false;
  SproutCardExportResult? _lastExport;

  Future<void> _copySummary() async {
    final g = widget.garden;
    final live = widget.liveGrowth;
    final text = [
      '轻芽温室 · ${g.today}',
      '今日标本：${live.displayTitle}（${live.score} 分）',
      '温室称号：${g.summary.treeTitle}',
      '累计绽放：${g.summary.totalBlooms} 朵 · 连续活跃 ${g.summary.currentStreak} 天',
      '品种图鉴：${g.unlockedVarietyCount}/${SproutVariety.values.length}',
    ].join('\n');
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    setState(() {
      _isError = false;
      _statusMsg = '已复制标本摘要';
    });
  }

  Future<void> _exportPngCard() async {
    setState(() {
      _exporting = true;
      _isError = false;
    });
    try {
      final boundary =
          _cardKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
      if (boundary == null) {
        throw StateError('无法定位标本卡片画布');
      }
      final img = await boundary.toImage(pixelRatio: kIsWeb ? 2.0 : 3.0);
      final data = await img.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) {
        throw StateError('渲染图片字节失败');
      }
      final pngBytes = data.buffer.asUint8List();
      final dayTag = widget.garden.today.isNotEmpty
          ? widget.garden.today
          : DateTime.now().toIso8601String().substring(0, 10);
      final result = await saveSproutCardPng(
        pngBytes,
        fileName: 'qingya-sprout-$dayTag.png',
      );
      if (!mounted) return;
      setState(() {
        _lastExport = result;
        _statusMsg = result.downloadedInBrowser
            ? '已开始下载：${result.savedPath}'
            : '已保存：${result.savedPath}';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isError = true;
        _statusMsg = '保存失败：$e';
      });
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final g = widget.garden;
    final live = widget.liveGrowth;
    final todaySpec = g.todaySpecimen;
    final poem = (live.isMaxStage && live.variety != null)
        ? live.variety!.poemZh
        : live.stage.descriptionZh;

    return Dialog(
      elevation: 0,
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      shape: const RoundedRectangleBorder(side: BorderSide.none),
      insetPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 20),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              RepaintBoundary(
                key: _cardKey,
                child: Container(
                  padding: const EdgeInsets.all(22),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(20),
                    gradient: const LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        Color(0xFF16241F),
                        Color(0xFF0E1618),
                        Color(0xFF0B1013),
                      ],
                    ),
                    border: Border.all(
                      color: const Color(0xFF4AE4A2).withValues(alpha: 0.28),
                    ),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x66000000),
                        blurRadius: 28,
                        offset: Offset(0, 12),
                      ),
                    ],
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          const Text(
                            '轻芽温室 · 标本典藏卡',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: Color(0xFFA7F3D0),
                              letterSpacing: 0.2,
                            ),
                          ),
                          const Spacer(),
                          Text(
                            g.today,
                            style: const TextStyle(
                              fontSize: 11.5,
                              color: Color(0xFF9CA3AF),
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      Container(
                        width: 140,
                        height: 140,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: RadialGradient(
                            colors: [
                              const Color(0xFF34D399).withValues(alpha: 0.20),
                              Colors.transparent,
                            ],
                          ),
                        ),
                        child: QingyaPottedSprout(
                          stage: live.stage,
                          variety: live.variety,
                          pot: g.profile.equippedPot,
                          mood: SproutMood.done,
                          size: 116,
                          glowStrength: 0.58,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        alignment: WrapAlignment.center,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            live.displayTitle,
                            style: const TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                            ),
                          ),
                          if (live.isMaxStage && live.variety != null)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0x24FBBF24),
                                borderRadius: BorderRadius.circular(99),
                              ),
                              child: Text(
                                live.variety!.rarity.labelZh,
                                style: const TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: Color(0xFFFDE68A),
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '${g.summary.treeTitle} · ${g.profile.equippedPot.labelZh} · ${live.score} 分',
                        style: const TextStyle(
                          fontSize: 11.5,
                          color: Color(0xFFD1D5DB),
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        child: Text(
                          todaySpec != null && todaySpec.note.trim().isNotEmpty
                              ? '“${todaySpec.note.trim()}”'
                              : poem,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: 11.5,
                            height: 1.42,
                            color: Color(0xFF9CA3AF),
                          ),
                        ),
                      ),
                      const SizedBox(height: 14),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.05),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: _DarkCardStat(
                                label: '累计绽放',
                                value: '${g.summary.totalBlooms} 朵',
                              ),
                            ),
                            Expanded(
                              child: _DarkCardStat(
                                label: '连续活跃',
                                value: '${g.summary.currentStreak} 天',
                              ),
                            ),
                            Expanded(
                              child: _DarkCardStat(
                                label: '品种图鉴',
                                value:
                                    '${g.unlockedVarietyCount}/${SproutVariety.values.length}',
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (_statusMsg != null) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: c.cardElevated,
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    border: Border.all(color: c.hairline),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _statusMsg!,
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: _isError ? c.confirm : c.done,
                        ),
                      ),
                      if (_lastExport != null &&
                          !_lastExport!.downloadedInBrowser) ...[
                        const SizedBox(height: 4),
                        Wrap(
                          spacing: 8,
                          alignment: WrapAlignment.center,
                          children: [
                            if (_lastExport!.canRevealInFolder)
                              TextButton.icon(
                                onPressed: () => revealExportedSproutCard(
                                  _lastExport!.savedPath,
                                ),
                                icon: const Icon(
                                  Icons.folder_open_rounded,
                                  size: 14,
                                ),
                                label: const Text('打开目录'),
                                style: TextButton.styleFrom(
                                  minimumSize: const Size(0, 28),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                  textStyle: const TextStyle(fontSize: 11.5),
                                ),
                              ),
                            TextButton.icon(
                              onPressed: () async {
                                await Clipboard.setData(
                                  ClipboardData(text: _lastExport!.savedPath),
                                );
                                if (!mounted) return;
                                setState(() => _statusMsg = '已复制图片路径');
                              },
                              icon: const Icon(Icons.link_rounded, size: 14),
                              label: const Text('复制路径'),
                              style: TextButton.styleFrom(
                                minimumSize: const Size(0, 28),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                ),
                                textStyle: const TextStyle(fontSize: 11.5),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: _copySummary,
                    icon: const Icon(Icons.copy_rounded, size: 14),
                    label: const Text('复制摘要'),
                  ),
                  FilledButton.icon(
                    onPressed: _exporting ? null : _exportPngCard,
                    icon: const Icon(Icons.download_rounded, size: 15),
                    label: Text(_exporting ? '保存中…' : '保存高清图卡'),
                  ),
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    style: TextButton.styleFrom(
                      foregroundColor: Colors.white.withValues(alpha: 0.85),
                      backgroundColor: Colors.black.withValues(alpha: 0.35),
                    ),
                    child: const Text('关闭'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DarkCardStat extends StatelessWidget {
  const _DarkCardStat({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          value,
          style: const TextStyle(
            fontSize: 14.5,
            fontWeight: FontWeight.w700,
            color: Colors.white,
            fontFeatures: kTabularFigures,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          style: const TextStyle(fontSize: 10.5, color: Color(0xFF9CA3AF)),
        ),
      ],
    );
  }
}

class _StatTile extends StatelessWidget {
  const _StatTile({required this.label, required this.value, this.sub});

  final String label;
  final String value;
  final String? sub;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w700,
              color: c.textPrimary,
              fontFeatures: kTabularFigures,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: c.textTertiary),
          ),
          if (sub != null) ...[
            const SizedBox(height: 1),
            Text(
              sub!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10,
                color: c.textTertiary,
                fontFeatures: kTabularFigures,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _SmallTagPill extends StatelessWidget {
  const _SmallTagPill({
    required this.text,
    required this.color,
    required this.softColor,
  });

  final String text;
  final Color color;
  final Color softColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
      decoration: BoxDecoration(
        color: softColor,
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}
