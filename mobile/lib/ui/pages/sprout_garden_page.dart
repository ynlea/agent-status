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
import '../../domain/models.dart';
import '../../domain/sprout_garden.dart';
import '../../domain/sprout_growth.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/skeleton.dart';
import '../widgets/common/smooth_scroll.dart';
import '../widgets/common/sprout_art.dart';
import '../widgets/common/sprout_draw_ceremony.dart';
import '../widgets/common/sprout_living_stage.dart';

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
  bool _collectionTabReverse = false;
  int _tapCount = 0;
  int _mistCount = 0;
  String? _mistWhisper;
  DateTime? _selectedMonth;
  String? _newlyStampedDay;
  bool _drawingToday = false;

  late final AnimationController _sealStampCtrl;
  late final SproutGardenNotifier _sproutRepo;
  late final QingyaScrollController _scrollCtrl = QingyaScrollController();

  @override
  void initState() {
    super.initState();
    _sproutRepo = ref.read(sproutGardenProvider.notifier);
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
    _scrollCtrl.dispose();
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
    setState(() {
      _tapCount++;
      _mistWhisper = null;
    });
  }

  void _handleMistPlant() {
    const mistNotes = [
      '叶片沾上细密水雾，舒展得更精神了。',
      '清润水珠落在盆土和叶尖，温室里透出淡淡草木气。',
      '轻轻喷上一层晨雾，花瓣在天光里更透亮了。',
    ];
    setState(() {
      _mistWhisper = mistNotes[_mistCount % mistNotes.length];
      _mistCount++;
    });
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
        if (!QingyaMotion.isReduced(context)) {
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
        barrierColor: Colors.black.withValues(alpha: 0.56),
        builder: (ctx) => SproutDrawCeremonyDialog(
          initialResult: res,
          pot: res.garden.profile.equippedPot,
          onDrawNext: () async {
            final nextRes =
                await ref.read(sproutGardenProvider.notifier).drawToday();
            if (mounted) _triggerPlantBounce();
            return nextRes;
          },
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
            maxWidth: kQingyaFluidMaxWidth,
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
                      todayMetrics: todayMetrics,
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
                  todayMetrics: todayMetrics,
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
                  final ultraWide = availW >= 1560;
                  final horizontalPad = availW >= 1800
                      ? 36.0
                      : (splitDesktop ? 28.0 : (availW >= 600 ? 20.0 : 16.0));
                  final colGap = ultraWide ? 20.0 : 16.0;
                  final bodyW = math.max(240.0, availW - horizontalPad * 2);
                  final leftColW =
                      splitDesktop ? (bodyW - colGap) * 11 / 24 : bodyW;
                  final rightColW =
                      splitDesktop ? (bodyW - colGap) * 13 / 24 : bodyW;

                  final sections = <Widget>[
                    if (splitDesktop) ...[
                      _GreenhousePulseBar(
                        garden: garden,
                        live: live,
                      ),
                      const SizedBox(height: 12),
                      IntrinsicHeight(
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Expanded(
                              flex: 11,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  RepaintBoundary(
                                    child: _buildHeroStageCard(
                                      context,
                                      garden,
                                      live,
                                      innerWidth: leftColW - 36,
                                    ),
                                  ),
                                  const SizedBox(height: 14),
                                  Expanded(
                                    child: RepaintBoundary(
                                      child: _buildShowcaseShelfCard(
                                        context,
                                        garden,
                                        innerWidth: leftColW - 36,
                                        stretchHeight: true,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            SizedBox(width: colGap),
                            Expanded(
                              flex: 13,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  RepaintBoundary(
                                    child: _buildSummaryCard(
                                      context,
                                      garden,
                                      innerWidth: rightColW - 32,
                                    ),
                                  ),
                                  const SizedBox(height: 14),
                                  RepaintBoundary(
                                    child: _buildCalendarCard(
                                      context,
                                      garden,
                                      months,
                                      activeMonth,
                                      compactCells: false,
                                    ),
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
                  ];

                  return ListView.builder(
                    controller: _scrollCtrl,
                    physics: qingyaScrollPhysics(alwaysScrollable: true),
                    cacheExtent: kQingyaScrollCacheExtent,
                    padding: EdgeInsets.fromLTRB(
                      horizontalPad,
                      16,
                      horizontalPad,
                      wide ? 32 : 40,
                    ),
                    itemCount: sections.length,
                    itemBuilder: (context, index) => sections[index],
                  );
                }

                final constrained = Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints:
                        const BoxConstraints(maxWidth: kQingyaFluidMaxWidth),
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
    UsageMetrics? todayMetrics,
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
      todayMetrics: todayMetrics,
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
    // 今日尚未抽第 1 朵花前，保持满叶待绽形态，不提前渲染默认品种花朵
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

  /// 将当日成长分按 3 个均分视觉区间映射到 0..1，使 150 / 500 / 1200 档位节点等距落位。
  double _tierBarProgress(int score, List<int> thresholds) {
    final t1 = thresholds.isNotEmpty ? thresholds[0] : 150;
    final t2 = thresholds.length > 1 ? thresholds[1] : 500;
    final t3 = thresholds.length > 2 ? thresholds[2] : 1200;
    if (score <= 0) return 0.0;
    if (score <= t1) return (score / t1) / 3.0;
    if (score <= t2) return (1.0 / 3.0) + ((score - t1) / (t2 - t1)) / 3.0;
    if (score <= t3) return (2.0 / 3.0) + ((score - t2) / (t3 - t2)) / 3.0;
    return 1.0;
  }

  /// 今日主舞台：每日最多 3 抽（150 / 500 / 1200 分）+ 15 抽典藏保底，扁平通透无冗余信息。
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
    final maxDraws =
        lottery.maxDrawsPerDay > 0 ? lottery.maxDrawsPerDay : kSproutMaxDailyDraws;
    final drawsUsed = lottery.todayDrawsUsed > 0
        ? lottery.todayDrawsUsed
        : (drawnToday ? 1 : 0);
    final drawsUnlocked = math
        .max(lottery.todayDrawsUnlocked, sproutUnlockedDrawsFromScore(effectiveScore))
        .clamp(drawsUsed, maxDraws);
    final drawsRemaining = math.max(0, drawsUnlocked - drawsUsed);
    final canDrawNow = drawsRemaining > 0;
    final nextSlot = (drawsUsed + 1).clamp(1, maxDraws);
    final nextBonus = sproutDrawBonusMultiplier(nextSlot);
    final isPityToday = lottery.todayIsPity || (todaySpec?.isPity == true);

    final unlockedLegendaries = {
      for (final a in garden.almanac)
        if (a.unlocked && a.variety.isLegendary) a.variety,
    };
    final missingLegendaries = [
      for (final leg in kSproutLegendaryPool)
        if (!unlockedLegendaries.contains(leg)) leg,
    ];
    final nextPityLabel = missingLegendaries.isNotEmpty
        ? '「${missingLegendaries.first.labelZh}」'
        : '传说典藏品种';

    final whisper = canDrawNow
        ? (lottery.remainingToPity <= 1
            ? '今日养分已达标，本次触发典藏保底，必出传说$nextPityLabel。'
            : (drawsUsed > 0
                ? '今日已解锁第 $nextSlot 抽（稀有与传说 ${nextBonus.toStringAsFixed(1)}×），再迎一株新花入棚。'
                : (drawsRemaining > 1
                    ? '今日养分充沛，已解锁 $drawsRemaining 次抽花机会，点击揭晓第 1 朵花。'
                    : '今日养分已满，抽取一株随机水彩花朵收入温室。')))
        : (_mistWhisper ??
            sproutWhisperText(
              live,
              tapIndex: _tapCount,
              cacheHitRate: todaySpec?.cacheHitRate,
              streak: summary.currentStreak,
            ));
    final isHarvestedToday = todaySpec?.isHarvested == true ||
        (_newlyStampedDay != null && _newlyStampedDay == garden.today);

    final accent = live.mood == SproutMood.confirm
        ? c.confirm
        : ((canDrawNow || drawnToday) ? c.working : c.done);

    Widget buildPedestal(double stageW, double stageH) {
      return QingyaGreenhouseWindowStage(
        stage: live.stage,
        variety: live.variety,
        pot: garden.profile.equippedPot,
        mood: live.mood,
        featuredBadge: garden.profile.featuredBadge,
        canDrawNow: canDrawNow && !drawnToday,
        width: stageW,
        height: stageH,
        onTapPlant: canDrawNow ? _handleDrawToday : _triggerPlantBounce,
        onMistPlant: (canDrawNow && !drawnToday) ? null : _handleMistPlant,
      );
    }

    final heroTitle = (drawnToday && drawnVariety != null)
        ? drawnVariety.labelZh
        : (canDrawNow ? '今日花朵待抽取' : live.displayTitle);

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
                  text: drawsRemaining > 1 ? '可抽 $drawsRemaining 次' : '可抽花',
                  color: c.working,
                  softColor: c.workingSoft,
                ),
              if (drawsUsed > 0)
                _SmallTagPill(
                  text: '今日 $drawsUsed/$maxDraws 抽',
                  color: c.done,
                  softColor: c.doneSoft,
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
              Text(
                GreenhouseSkyPhase.fromHour(DateTime.now().hour).labelZh,
                style: TextStyle(fontSize: 12, color: c.textTertiary),
              ),
              if (effectiveScore > 0)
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
          const SizedBox(height: 8),
          GestureDetector(
            onTap: _triggerPlantBounce,
            behavior: HitTestBehavior.opaque,
            child: AnimatedSwitcher(
              duration: QingyaMotion.duration(context, QingyaMotion.standard),
              child: Container(
                key: ValueKey(whisper),
                padding: const EdgeInsets.only(left: 10, top: 1, bottom: 1),
                decoration: BoxDecoration(
                  border: Border(
                    left: BorderSide(
                      color: accent.withValues(alpha: c.isDark ? 0.55 : 0.45),
                      width: 2,
                    ),
                  ),
                ),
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
      final drawBtnLabel = _drawingToday
          ? '抽取中…'
          : (drawsUsed == 0
              ? '抽取今日花朵'
              : (nextBonus > 1.0
                  ? '再抽第 $nextSlot 朵 · ${nextBonus.toStringAsFixed(1)}×'
                  : '再抽第 $nextSlot 朵'));
      return Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          if (canDrawNow)
            FilledButton.icon(
              onPressed: _drawingToday ? null : _handleDrawToday,
              icon: const Icon(Icons.auto_awesome_rounded, size: 15),
              label: Text(drawBtnLabel),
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
      final thresholds = lottery.drawThresholds.length == kSproutMaxDailyDraws
          ? lottery.drawThresholds
          : kSproutDrawThresholds;
      final drawsBySlot = {
        for (final d in lottery.todayDraws) d.slot: d,
      };
      final nextUnlockScore = sproutNextDrawThreshold(effectiveScore);
      final tierProgress = _tierBarProgress(effectiveScore, thresholds);
      final String tierRightText;
      if (drawsUnlocked >= maxDraws) {
        tierRightText = drawsRemaining > 0
            ? '3 抽已全部解锁 · 剩 $drawsRemaining 次'
            : '今日 3 抽已全部完成';
      } else {
        final nextTierIdx = drawsUnlocked + 1;
        final remain = (nextUnlockScore - effectiveScore).clamp(1, nextUnlockScore);
        final nextTierBonus = sproutDrawBonusMultiplier(nextTierIdx);
        tierRightText = nextTierBonus > 1.0
            ? '再添 $remain 分解锁第 $nextTierIdx 抽（${nextTierBonus.toStringAsFixed(1)}×）'
            : '还差 $remain 分解锁第 1 抽';
      }

      final pityTarget =
          lottery.pityTarget > 0 ? lottery.pityTarget : kSproutLotteryPityTarget;
      final pityCount = lottery.pityCount.clamp(0, pityTarget);
      final remToPity = (pityTarget - pityCount).clamp(1, pityTarget);
      final pityRatio = (pityCount / pityTarget).clamp(0.0, 1.0);
      final pityHint = canDrawNow && remToPity <= 1
          ? '本次必出传说$nextPityLabel'
          : (remToPity <= 1
              ? '下次必出传说$nextPityLabel'
              : '再抽 $remToPity 次必出传说典藏');

      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 4,
            children: [
              Text(
                '今日成长 $effectiveScore 分 · 已解锁 $drawsUnlocked/$maxDraws 抽',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: c.textPrimary,
                  fontFeatures: kTabularFigures,
                ),
              ),
              Text(
                tierRightText,
                style: TextStyle(
                  fontSize: 11.5,
                  color: canDrawNow ? c.working : c.textTertiary,
                  fontWeight: canDrawNow ? FontWeight.w600 : FontWeight.w400,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ],
          ),
          const SizedBox(height: 7),
          Container(
            height: 5.5,
            decoration: BoxDecoration(
              color: c.surfaceSubtle,
              borderRadius: BorderRadius.circular(QingyaRadius.pill),
            ),
            alignment: Alignment.centerLeft,
            child: TweenAnimationBuilder<double>(
              tween: Tween<double>(end: tierProgress),
              duration: const Duration(milliseconds: 320),
              curve: Curves.easeOutCubic,
              builder: (context, val, _) => val <= 0.005
                  ? const SizedBox.shrink()
                  : FractionallySizedBox(
                      widthFactor: val.clamp(0.03, 1.0),
                      child: Container(
                        height: 5.5,
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            colors: [
                              c.done.withValues(alpha: 0.78),
                              canDrawNow ? c.working : c.done,
                            ],
                          ),
                          borderRadius:
                              BorderRadius.circular(QingyaRadius.pill),
                        ),
                      ),
                    ),
            ),
          ),
          const SizedBox(height: 7),
          // 每日 3 档花槽胶囊（150 / 500·1.2× / 1200·1.5×）
          Row(
            children: [
              for (var slot = 1; slot <= maxDraws; slot++) ...[
                if (slot > 1) const SizedBox(width: 6),
                Expanded(
                  child: _buildDailySlotBadge(
                    c,
                    slot: slot,
                    threshold: thresholds[slot - 1],
                    draw: drawsBySlot[slot],
                    unlocked: slot <= drawsUnlocked,
                    onTapReady: canDrawNow ? _handleDrawToday : null,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 12),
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
          if (pityTarget <= 16)
            SizedBox(
              height: 6,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var step = 0; step < pityTarget; step++) ...[
                    if (step > 0) const SizedBox(width: 2.5),
                    Expanded(
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 240),
                        decoration: BoxDecoration(
                          color: step < pityCount
                              ? Color.lerp(
                                  c.working.withValues(alpha: 0.72),
                                  c.working,
                                  (step + 1) / pityTarget,
                                )
                              : (step == pityTarget - 1
                                  ? c.workingSoft
                                  : c.surfaceSubtle),
                          borderRadius:
                              BorderRadius.circular(QingyaRadius.pill),
                          border: step == pityTarget - 1 && step >= pityCount
                              ? Border.all(
                                  color: c.working.withValues(alpha: 0.42),
                                  width: 0.8,
                                )
                              : null,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            )
          else
            Container(
              height: 5.5,
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(QingyaRadius.pill),
              ),
              alignment: Alignment.centerLeft,
              child: TweenAnimationBuilder<double>(
                tween: Tween<double>(end: pityRatio),
                duration: const Duration(milliseconds: 320),
                curve: Curves.easeOutCubic,
                builder: (context, val, _) => val <= 0.005
                    ? const SizedBox.shrink()
                    : FractionallySizedBox(
                        widthFactor: val.clamp(0.03, 1.0),
                        child: Container(
                          height: 5.5,
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              colors: [
                                c.working.withValues(alpha: 0.72),
                                c.working,
                              ],
                            ),
                            borderRadius:
                                BorderRadius.circular(QingyaRadius.pill),
                          ),
                        ),
                      ),
              ),
            ),
        ],
      );
    }

    final cardW = math.max(200.0, innerWidth);
    final compactMobile = cardW < 420;

    return DashboardCard(
      padding: EdgeInsets.zero,
      backgroundColor: Color.lerp(c.card, accent, c.isDark ? 0.045 : 0.018),
      borderColor: canDrawNow
          ? c.working.withValues(alpha: c.isDark ? 0.34 : 0.25)
          : null,
      expandChild: stretchHeight,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: stretchHeight ? MainAxisSize.max : MainAxisSize.min,
        children: [
          SizedBox(
            height: 2,
            child: ColoredBox(color: accent.withValues(alpha: 0.78)),
          ),
          Padding(
            padding: const EdgeInsets.all(18),
            child: compactMobile
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          buildPedestal(104, 124),
                          const SizedBox(width: 14),
                          Expanded(child: buildHeaderAndPoem(compact: true)),
                        ],
                      ),
                      const SizedBox(height: 12),
                      buildActionRow(),
                      const SizedBox(height: 14),
                      const QingyaDashedDivider(),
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
                          buildPedestal(144, 166),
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
                          const QingyaDashedDivider(),
                          const SizedBox(height: 14),
                          buildFlatProgressSection(),
                        ],
                      ),
                    ],
                  ),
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

                Widget buildPotItem(SproutDaySpecimen spec, int idx) {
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
                                width: 36,
                                height: 6,
                                margin: const EdgeInsets.only(bottom: 1),
                                decoration: BoxDecoration(
                                  gradient: RadialGradient(
                                    colors: [
                                      Colors.black.withValues(
                                        alpha: c.isDark ? 0.42 : 0.16,
                                      ),
                                      Colors.transparent,
                                    ],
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
                                size: 68,
                                glowStrength: spec.isRecord ? 0.42 : 0.24,
                                swayPhaseOffset: idx * 1.15,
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
                          for (var i = 0; i < shelf.length; i++)
                            buildPotItem(shelf[i], i),
                        ],
                      ),
                      // 温润双层木质温室窗台花架
                      Container(
                        height: 9,
                        margin: const EdgeInsets.symmetric(horizontal: 4),
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: c.isDark
                                ? const [Color(0xFF42372C), Color(0xFF28221C)]
                                : const [Color(0xFFEBE0CE), Color(0xFFD5C3A8)],
                          ),
                          borderRadius:
                              BorderRadius.circular(QingyaRadius.pill),
                          border: Border.all(color: plankRim, width: 0.7),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(
                                alpha: c.isDark ? 0.34 : 0.10,
                              ),
                              blurRadius: 6,
                              offset: const Offset(0, 3),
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
              const Spacer(),
              if (shelf.isNotEmpty)
                Text(
                  '${shelf.length} 株陈列',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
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
        accent: c.done,
      ),
      (
        label: '连续活跃',
        value: '${summary.currentStreak} 天',
        sub: summary.longestStreak > summary.currentStreak
            ? '最长 ${summary.longestStreak} 天'
            : null,
        accent: c.working,
      ),
      (
        label: '单日最高',
        value: '${summary.bestDayScore} 分',
        sub: summary.bestDay.length >= 10
            ? summary.bestDay.substring(5)
            : null,
        accent: c.primary,
      ),
      (
        label: '活跃天数',
        value: '${summary.totalActiveDays} 天',
        sub: null,
        accent: c.textTertiary,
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
                    if (i > 0)
                      Container(
                        width: 1,
                        margin: const EdgeInsets.symmetric(vertical: 4),
                        color: c.divider.withValues(alpha: 0.72),
                      ),
                    Expanded(
                      child: _StatTile(
                        label: cells[i].label,
                        value: cells[i].value,
                        sub: cells[i].sub,
                        accent: cells[i].accent,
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
                          accent: cells[0].accent,
                        ),
                      ),
                      Container(
                        width: 1,
                        margin: const EdgeInsets.symmetric(vertical: 4),
                        color: c.divider.withValues(alpha: 0.72),
                      ),
                      Expanded(
                        child: _StatTile(
                          label: cells[1].label,
                          value: cells[1].value,
                          sub: cells[1].sub,
                          accent: cells[1].accent,
                        ),
                      ),
                    ],
                  ),
                ),
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 10),
                  child: QingyaDashedDivider(),
                ),
                IntrinsicHeight(
                  child: Row(
                    children: [
                      Expanded(
                        child: _StatTile(
                          label: cells[2].label,
                          value: cells[2].value,
                          sub: cells[2].sub,
                          accent: cells[2].accent,
                        ),
                      ),
                      Container(
                        width: 1,
                        margin: const EdgeInsets.symmetric(vertical: 4),
                        color: c.divider.withValues(alpha: 0.72),
                      ),
                      Expanded(
                        child: _StatTile(
                          label: cells[3].label,
                          value: cells[3].value,
                          sub: cells[3].sub,
                          accent: cells[3].accent,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          if (summary.nextLevelBlooms > 0) ...[
            const SizedBox(height: 13),
            const QingyaDashedDivider(),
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
            const SizedBox(height: 7),
            Container(
              height: 4.5,
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(QingyaRadius.pill),
              ),
              alignment: Alignment.centerLeft,
              child: summary.treeProgress <= 0
                  ? null
                  : FractionallySizedBox(
                      widthFactor: summary.treeProgress.clamp(0.04, 1.0),
                      child: Container(
                        height: 4.5,
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            colors: [c.done, c.primary],
                          ),
                          borderRadius:
                              BorderRadius.circular(QingyaRadius.pill),
                        ),
                      ),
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
      monthBlooms += byDay[key]?.effectiveDrawCount ?? 0;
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
      final drawCount = spec?.effectiveDrawCount ?? 0;
      final isDrawPending = spec?.drawPending == true;
      final showMystery = isDrawPending && !isBloom;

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
                      color: c.primary.withValues(alpha: 0.78),
                      width: 1.25,
                    )
                  : (isBloom
                      ? Border.all(
                          color: c.done.withValues(alpha: c.isDark ? 0.24 : 0.16),
                          width: 0.75,
                        )
                      : (isDrawPending
                          ? Border.all(
                              color: c.working.withValues(alpha: 0.32),
                              width: 0.85,
                            )
                          : null)),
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
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            Center(
                              child: showMystery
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
                            if (drawCount > 1)
                              Positioned(
                                right: 0,
                                bottom: 0,
                                child: Text(
                                  '×$drawCount',
                                  textScaler: TextScaler.noScaling,
                                  style: TextStyle(
                                    fontSize: 8.5,
                                    height: 1.0,
                                    fontWeight: FontWeight.w700,
                                    color: c.working,
                                    fontFeatures: kTabularFigures,
                                  ),
                                ),
                              ),
                          ],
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
          const QingyaDashedDivider(),
          const SizedBox(height: 8),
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
                onChanged: (idx) => setState(() {
                  _collectionTabReverse = idx < _collectionTab;
                  _collectionTab = idx;
                }),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        QingyaSharedAxisSwitcher(
          reverse: _collectionTabReverse,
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
          padding: EdgeInsets.zero,
          borderColor: item.unlocked
              ? rarityColor.withValues(alpha: c.isDark ? 0.26 : 0.18)
              : null,
          expandChild: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (item.unlocked)
                SizedBox(
                  height: 2,
                  child: ColoredBox(
                    color: rarityColor.withValues(alpha: 0.78),
                  ),
                ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          _SmallTagPill(
                            text: v.rarity.labelZh,
                            color: item.unlocked ? rarityColor : c.textTertiary,
                            softColor:
                                (item.unlocked ? rarityColor : c.textTertiary)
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
                      const SizedBox(height: 6),
                      Center(
                        child: Container(
                          width: 72,
                          height: 72,
                          decoration: item.unlocked
                              ? BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: rarityColor.withValues(
                                    alpha: c.isDark ? 0.10 : 0.06,
                                  ),
                                )
                              : null,
                          alignment: Alignment.center,
                          child: QingyaPlantArt(
                            stage: SproutStage.bloom,
                            variety: v,
                            mood: item.unlocked
                                ? SproutMood.done
                                : SproutMood.offline,
                            size: 62,
                            locked: !item.unlocked,
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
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
                      const SizedBox(height: 3),
                      Expanded(
                        child: Text(
                          item.unlocked ? v.poemZh : v.conditionZh,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 11,
                            height: 1.35,
                            color: c.textTertiary,
                          ),
                        ),
                      ),
                      if (item.unlocked && item.firstDay.isNotEmpty) ...[
                        const QingyaDashedDivider(),
                        const SizedBox(height: 5),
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
                    ],
                  ),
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
        final badgeAccent = item.featured
            ? c.working
            : (item.unlocked ? c.done.withValues(alpha: 0.58) : null);
        return DashboardCard(
          padding: EdgeInsets.zero,
          borderColor: item.featured
              ? c.working.withValues(alpha: c.isDark ? 0.36 : 0.28)
              : null,
          expandChild: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (badgeAccent != null)
                SizedBox(
                  height: 2,
                  child: ColoredBox(color: badgeAccent),
                ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Center(
                        child: Container(
                          width: 60,
                          height: 60,
                          decoration: item.unlocked
                              ? BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: (item.featured ? c.working : c.done)
                                      .withValues(alpha: c.isDark ? 0.11 : 0.07),
                                )
                              : null,
                          alignment: Alignment.center,
                          child: QingyaMilestoneBadgeArt(
                            badge: b,
                            size: 48,
                            unlocked: item.unlocked,
                          ),
                        ),
                      ),
                      const SizedBox(height: 7),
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
                        QingyaProgressBar(
                          value: item.ratio,
                          height: 4,
                          color: c.done,
                          trackColor: c.surfaceSubtle,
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
                ),
              ),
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
          padding: EdgeInsets.zero,
          borderColor: item.equipped
              ? c.done.withValues(alpha: c.isDark ? 0.38 : 0.30)
              : null,
          expandChild: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (item.equipped)
                SizedBox(
                  height: 2,
                  child: ColoredBox(color: c.done),
                ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Center(
                        child: Container(
                          width: 72,
                          height: 72,
                          decoration: item.unlocked
                              ? BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: (item.equipped ? c.done : c.surfaceSubtle)
                                      .withValues(
                                        alpha: item.equipped
                                            ? (c.isDark ? 0.11 : 0.07)
                                            : (c.isDark ? 0.45 : 0.65),
                                      ),
                                )
                              : null,
                          alignment: Alignment.center,
                          child: QingyaPotArt(
                            pot: p,
                            size: 62,
                            locked: !item.unlocked,
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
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
                      const SizedBox(height: 3),
                      Expanded(
                        child: Text(
                          p.descriptionZh,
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
  /// 每日三档抽花槽位胶囊（150 / 500·1.2× / 1200·1.5×）。
  Widget _buildDailySlotBadge(
    QingyaPalette c, {
    required int slot,
    required int threshold,
    required SproutDayDraw? draw,
    required bool unlocked,
    VoidCallback? onTapReady,
  }) {
    final mult = sproutDrawBonusMultiplier(slot);
    final isReady = draw == null && unlocked;
    final label = draw != null
        ? draw.variety.labelZh
        : (isReady
            ? (mult > 1.0 ? '可抽 ${mult.toStringAsFixed(1)}×' : '可抽取')
            : (mult > 1.0
                ? '$threshold分 · ${mult.toStringAsFixed(1)}×'
                : '$threshold分'));

    final borderColor = draw != null
        ? c.done.withValues(alpha: c.isDark ? 0.34 : 0.28)
        : (isReady
            ? c.working.withValues(alpha: c.isDark ? 0.50 : 0.42)
            : c.hairline);
    final bgColor = draw != null
        ? c.doneSoft.withValues(alpha: c.isDark ? 0.38 : 0.55)
        : (isReady
            ? c.workingSoft.withValues(alpha: c.isDark ? 0.45 : 0.65)
            : c.surfaceSubtle.withValues(alpha: c.isDark ? 0.55 : 0.72));

    final child = Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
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
              size: 15,
              glowStrength: 0.20,
            )
          else
            Icon(
              isReady ? Icons.auto_awesome_rounded : Icons.lock_outline_rounded,
              size: 11.5,
              color: isReady ? c.working : c.textTertiary,
            ),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: draw != null || isReady
                    ? FontWeight.w600
                    : FontWeight.w400,
                color: draw != null
                    ? c.textPrimary
                    : (isReady ? c.working : c.textTertiary),
                fontFeatures: kTabularFigures,
              ),
            ),
          ),
        ],
      ),
    );

    if (isReady && onTapReady != null) {
      return GestureDetector(
        onTap: onTapReady,
        child: child,
      );
    }
    return child;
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
                child: (s.drawPending && s.variety == null)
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
                        if (s.effectiveDrawCount > 1)
                          _SmallTagPill(
                            text: '共 ${s.effectiveDrawCount} 株',
                            color: c.working,
                            softColor: c.workingSoft,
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
                      (s.drawPending && s.variety == null)
                          ? '今日成长分已达抽花门槛（150 / 500 / 1200 分），回到主舞台即可抽取花朵。'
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
          if (s.draws.length > 1) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(QingyaRadius.md),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '当日收获（${s.draws.length} 株）',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: c.textSecondary,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      for (var i = 0; i < s.draws.length; i++) ...[
                        if (i > 0) const SizedBox(width: 8),
                        Expanded(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 7,
                            ),
                            decoration: BoxDecoration(
                              color: c.card,
                              borderRadius:
                                  BorderRadius.circular(QingyaRadius.sm),
                              border: Border.all(color: c.hairline, width: 0.7),
                            ),
                            child: Column(
                              children: [
                                QingyaPlantArt(
                                  stage: SproutStage.bloom,
                                  variety: s.draws[i].variety,
                                  mood: SproutMood.done,
                                  size: 28,
                                  glowStrength: 0.25,
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  s.draws[i].variety.labelZh,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: c.textPrimary,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  '第 ${s.draws[i].slot} 抽 · ${s.draws[i].variety.rarity.labelZh}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 10,
                                    color: c.textTertiary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ],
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

class _GreenhousePulseBar extends StatelessWidget {
  const _GreenhousePulseBar({
    required this.garden,
    required this.live,
  });

  final SproutGardenSnapshot garden;
  final SproutGrowthState live;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final todaySpec = garden.todaySpecimen;
    final drawnVariety = garden.lottery.todayVariety ?? todaySpec?.variety;
    final drawnToday = garden.lottery.drawnToday ||
        (todaySpec?.isBloom == true && drawnVariety != null);
    final effectiveScore = math.max(live.score, todaySpec?.score ?? 0);
    final maxDraws = garden.lottery.maxDrawsPerDay > 0
        ? garden.lottery.maxDrawsPerDay
        : kSproutMaxDailyDraws;
    final drawsUsed = garden.lottery.todayDrawsUsed > 0
        ? garden.lottery.todayDrawsUsed
        : (drawnToday ? 1 : 0);
    final drawsUnlocked = math
        .max(
          garden.lottery.todayDrawsUnlocked,
          sproutUnlockedDrawsFromScore(effectiveScore),
        )
        .clamp(drawsUsed, maxDraws);
    final drawsRemaining = math.max(0, drawsUnlocked - drawsUsed);
    final canDrawNow = drawsRemaining > 0;
    final dotColor = canDrawNow ? c.working : c.done;
    final skyPhase = GreenhouseSkyPhase.fromHour(DateTime.now().hour);

    Widget statSpan(String value, String label, {Color? valueColor}) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            value,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: valueColor ?? c.textPrimary,
              fontFeatures: kTabularFigures,
            ),
          ),
          if (label.isNotEmpty) ...[
            const SizedBox(width: 3),
            Text(
              label,
              style: TextStyle(fontSize: 12, color: c.textTertiary),
            ),
          ],
        ],
      );
    }

    Widget dotSep() => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Text('·', style: TextStyle(color: c.textTertiary)),
        );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              runSpacing: 6,
              children: [
                QingyaBreathingDot(
                  color: dotColor,
                  size: 7,
                  breathing: canDrawNow || drawnToday,
                ),
                const SizedBox(width: 8),
                Text(
                  '${skyPhase.labelZh}温室',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
                dotSep(),
                statSpan(
                  '${garden.unlockedVarietyCount}/${SproutVariety.values.length}',
                  '品种图鉴',
                ),
                dotSep(),
                statSpan(
                  '${garden.unlockedBadgeCount}/${SproutBadgeKind.values.length}',
                  '里程碑',
                ),
                dotSep(),
                Text(
                  garden.profile.equippedPot.labelZh,
                  style: TextStyle(fontSize: 12, color: c.textTertiary),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          _SmallTagPill(
            text: canDrawNow
                ? (drawsRemaining > 1
                    ? '今日可抽 $drawsRemaining 朵'
                    : '今日可抽花')
                : (drawnToday
                    ? '今日已抽 $drawsUsed/$maxDraws'
                    : '今日生长中'),
            color: canDrawNow ? c.working : c.done,
            softColor: canDrawNow ? c.workingSoft : c.doneSoft,
          ),
        ],
      ),
    );
  }
}

class _StatTile extends StatelessWidget {
  const _StatTile({
    required this.label,
    required this.value,
    this.sub,
    this.accent,
  });

  final String label;
  final String value;
  final String? sub;
  final Color? accent;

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
          const SizedBox(height: 3),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (accent != null) ...[
                Container(
                  width: 4.5,
                  height: 4.5,
                  decoration: BoxDecoration(
                    color: accent,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 4),
              ],
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: c.textTertiary),
                ),
              ),
            ],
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
