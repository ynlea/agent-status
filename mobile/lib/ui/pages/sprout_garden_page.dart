import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/repo/sprout_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../data/repo/usage_repository.dart';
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
import '../widgets/common/sprout_draw_ceremony.dart';
import '../widgets/common/sprout_living_stage.dart';
import '../widgets/sprout/sprout_almanac_tab.dart';
import '../widgets/sprout/sprout_calendar_tab.dart';
import '../widgets/sprout/sprout_conservatory_hero.dart';
import '../widgets/sprout/sprout_dressing_tab.dart';
import '../widgets/sprout/sprout_share_card_dialog.dart';
import '../widgets/sprout/sprout_showcase_shelf.dart';
import '../widgets/sprout/sprout_theme_tokens.dart';

/// 轻芽温室主页面：
/// - 顶栏四页签直达（温室 / 图鉴 / 装扮 / 日历），彻底免除向下翻找图鉴
/// - 温室主屏一屏闭环呈现沉浸活物花窗、三抽成长与花缘、玻璃木艺五槽展示架与标准指标带
class SproutGardenPage extends ConsumerStatefulWidget {
  const SproutGardenPage({super.key, this.managedByShell = false});

  final bool managedByShell;

  @override
  ConsumerState<SproutGardenPage> createState() => _SproutGardenPageState();
}

class _SproutGardenPageState extends ConsumerState<SproutGardenPage>
    with TickerProviderStateMixin {
  int _activeTab = 0; // 0: 温室, 1: 图鉴, 2: 装扮, 3: 日历
  bool _tabReverse = false;
  int _tapCount = 0;
  int _mistCount = 0;
  int _mistTriggerTick = 0;
  int _breezeTriggerTick = 0;
  int _critterCount = 0;
  String? _customWhisper;
  GreenhouseSkyPhase? _skyPhaseOverride;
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
      duration: const Duration(milliseconds: 520),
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

  void _switchTab(int next) {
    if (next == _activeTab) return;
    setState(() {
      _tabReverse = next < _activeTab;
      _activeTab = next;
    });
    if (_scrollCtrl.hasClients) {
      _scrollCtrl.jumpTo(0);
    }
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
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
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
      _customWhisper = null;
    });
  }

  void _handleMistPlant() {
    const mistNotes = [
      '叶片沾上细密水雾，舒展得更精神了。',
      '清润水珠落在盆土和叶尖，温室里透出淡淡草木气。',
      '轻轻喷上一层晨雾，花瓣在天光里更透亮了。',
    ];
    qingyaHapticLight();
    setState(() {
      _customWhisper = mistNotes[_mistCount % mistNotes.length];
      _mistCount++;
      _mistTriggerTick++;
    });
  }

  void _handleTriggerBreeze() {
    const breezeNotes = [
      '一阵穿堂微风拂过花窗，展示架上的盆栽也跟着轻晃起来。',
      '窗外清风斜斜穿过玻璃顶，叶影与花瓣轻轻摇曳。',
    ];
    qingyaHapticSelection();
    setState(() {
      _customWhisper = breezeNotes[_breezeTriggerTick % breezeNotes.length];
      _breezeTriggerTick++;
    });
  }

  void _handleTapCritter() {
    const critterNotes = [
      '小生灵被你轻轻惊起，绕着花枝打了个旋又落了回来。',
      '翅尖沾了点花露，在玻璃窗前画出一道淡淡弧光。',
    ];
    setState(() {
      _customWhisper = critterNotes[_critterCount % critterNotes.length];
      _critterCount++;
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
      _showSnack(badge == null ? '已取消展示徽章' : '已设为景窗展示角标');
    } catch (e) {
      _showSnack('更新展示徽章失败：$e', isError: true);
    }
  }

  Future<void> _handleSaveShowcaseSlots(List<SproutShowcaseSlot> slots) async {
    try {
      await ref.read(sproutGardenProvider.notifier).updateShowcaseSlots(slots);
      _showSnack(slots.isEmpty ? '已恢复自动精选陈列' : '展示架陈列已同步');
    } catch (e) {
      _showSnack('保存展示架失败：$e', isError: true);
    }
  }

  Future<void> _handleAddSpecimenToShelf(
    SproutGardenSnapshot garden,
    SproutDaySpecimen specimen, {
    SproutVariety? preferredVariety,
  }) async {
    if (!specimen.isBloom) return;
    var drawSlot = 0;
    if (preferredVariety != null && specimen.draws.length > 1) {
      for (final d in specimen.draws) {
        if (d.variety == preferredVariety) {
          drawSlot = d.slot;
          break;
        }
      }
    }
    final current = [
      for (final e in garden.resolvedShowcaseEntries) e.toSlot(),
    ];
    final candidate = SproutShowcaseSlot(
      day: specimen.day,
      drawSlot: drawSlot,
    );
    if (current.any((s) => s.identityKey == candidate.identityKey)) {
      _showSnack('这株标本已经在精选花架上了');
      return;
    }
    final next = List<SproutShowcaseSlot>.from(current);
    if (next.length >= kSproutMaxShowcaseSlots) {
      next.removeLast();
    }
    next.insert(0, candidate);
    await _handleSaveShowcaseSlots(next);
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
      _showSnack('标本已盖章收录');
    } catch (e) {
      _showSnack('收录失败：$e', isError: true);
    }
  }

  Future<void> _handleTogglePin(String day, bool nextPinned) async {
    try {
      qingyaHapticSelection();
      await ref
          .read(sproutGardenProvider.notifier)
          .togglePinDay(day, nextPinned);
      _showSnack(nextPinned ? '已置顶至精选花架' : '已取消花架置顶');
    } catch (e) {
      _showSnack('更新置顶失败：$e', isError: true);
    }
  }

  Future<void> _handleSaveNote(String day, String text) async {
    try {
      await ref.read(sproutGardenProvider.notifier).saveDayNote(day, text);
      _showSnack('手记已保存');
    } catch (e) {
      _showSnack('保存手记失败：$e', isError: true);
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
      if (mounted) {
        // 抽花仪式结束后轻拂一阵庆贺微风，串联主舞台与展示架反馈
        setState(() => _breezeTriggerTick++);
      }
    } catch (e) {
      _showSnack('抽花失败：$e', isError: true);
    } finally {
      if (mounted) setState(() => _drawingToday = false);
    }
  }

  void _openDayDetail(
    SproutGardenSnapshot garden,
    SproutDaySpecimen specimen,
    SproutPot pot, {
    required bool isToday,
  }) {
    unawaited(
      showQingyaAdaptiveSheet<void>(
        context: context,
        desktopMaxWidth: 460,
        builder: (ctx) => SproutDaySpecimenSheet(
          specimen: specimen,
          pot: pot,
          onSaveNote: (text) => _handleSaveNote(specimen.day, text),
          onHarvest: specimen.isBloom && !specimen.isHarvested
              ? () => _handleHarvestDay(specimen.day, isToday: isToday)
              : null,
          onTogglePin: specimen.isBloom
              ? (nextPinned) => _handleTogglePin(specimen.day, nextPinned)
              : null,
          onAddToShelf: specimen.isBloom
              ? () async {
                  Navigator.of(ctx).pop();
                  await _handleAddSpecimenToShelf(garden, specimen);
                }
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
        builder: (ctx) => SproutShareCardDialog(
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
    final drawnVariety = garden.lottery.todayVariety ?? todaySpec?.variety;
    final drawnToday = garden.lottery.drawnToday ||
        (todaySpec?.isBloom == true && drawnVariety != null);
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

  String _resolveHeroWhisper(
    SproutGardenSnapshot garden,
    SproutGrowthState live,
  ) {
    final lottery = garden.lottery;
    final todaySpec = garden.todaySpecimen;
    final effectiveScore = math.max(live.score, todaySpec?.score ?? 0);
    final drawnToday = lottery.drawnToday ||
        (todaySpec?.isBloom == true &&
            (lottery.todayVariety ?? todaySpec?.variety) != null);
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
        .clamp(drawsUsed, maxDraws);
    final drawsRemaining = math.max(0, drawsUnlocked - drawsUsed);
    final canDrawNow = drawsRemaining > 0;

    if (canDrawNow) {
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
      final nextSlot = (drawsUsed + 1).clamp(1, maxDraws);
      final nextBonus = sproutDrawBonusMultiplier(nextSlot);
      if (lottery.remainingToPity <= 1) {
        return '今日养分已达标，本次触发典藏保底，必出传说$nextPityLabel。';
      }
      if (drawsUsed > 0) {
        return '今日已解锁第 $nextSlot 抽（稀有与传说 ${nextBonus.toStringAsFixed(1)}×），再迎一株新花入棚。';
      }
      if (drawsRemaining > 1) {
        return '今日养分充沛，已解锁 $drawsRemaining 次抽花机会，点击揭晓第 1 朵花。';
      }
      return '今日养分已满，抽取一株随机水彩花朵收入温室。';
    }
    return _customWhisper ??
        sproutWhisperText(
          live,
          tapIndex: _tapCount,
          cacheHitRate: todaySpec?.cacheHitRate,
          streak: garden.summary.currentStreak,
        );
  }

  @override
  Widget build(BuildContext context) {
    return ShellFreezeConsumer(builder: _buildContent);
  }

  Widget _buildContent(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final wide = isWideLayout(context);
    final screenW = MediaQuery.sizeOf(context).width;
    final headerInlineTabs = screenW >= 780;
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

    final tabSwitcher = SegmentedToggle<int>(
      compact: !wide,
      value: _activeTab,
      options: const [
        (0, '温室'),
        (1, '图鉴'),
        (2, '装扮'),
        (3, '日历'),
      ],
      onChanged: _switchTab,
    );

    final gardenValue = gardenAsync.valueOrNull;
    final activeSkyPhase =
        _skyPhaseOverride ?? GreenhouseSkyPhase.fromHour(DateTime.now().hour);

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
            titleTrailing: headerInlineTabs
                ? Padding(
                    padding: const EdgeInsets.only(left: 10),
                    child: tabSwitcher,
                  )
                : (gardenValue != null
                    ? SproutTagPill(
                        text: gardenValue.summary.treeTitle,
                        color: c.done,
                        softColor: c.doneSoft,
                      )
                    : null),
            actions: [
              if (headerInlineTabs && gardenValue != null)
                SproutTagPill(
                  text:
                      'Lv.${gardenValue.summary.treeLevel} ${gardenValue.summary.treeTitle}',
                  color: c.done,
                  softColor: c.doneSoft,
                ),
              if (gardenValue != null)
                QingyaHeaderIconButton(
                  icon: Icons.ios_share_rounded,
                  tooltip: '生成温室标本卡',
                  onTap: () {
                    final live = _mergeLiveGrowth(
                      gardenValue,
                      connected: liveStats.connected,
                      confirmCount: liveStats.confirm,
                      workingCount: liveStats.working,
                      doneCount: liveStats.done,
                      todayTokens: todayMetrics?.realUsage,
                      todayEvents: todayMetrics?.eventCount ?? 0,
                      todayMetrics: todayMetrics,
                    );
                    _openShareCard(gardenValue, live);
                  },
                ),
              QingyaHeaderIconButton(
                icon: Icons.refresh_rounded,
                tooltip: '刷新温室',
                loading: gardenAsync.isLoading,
                onTap: _refresh,
              ),
            ],
            bottom: !headerInlineTabs
                ? Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Center(child: tabSwitcher),
                  )
                : null,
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
                    connected: liveStats.connected,
                    confirmCount: liveStats.confirm,
                    workingCount: liveStats.working,
                    doneCount: liveStats.done,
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
                  final todaySpec = garden.todaySpecimen;
                  final isHarvestedToday = todaySpec?.isHarvested == true ||
                      (_newlyStampedDay != null &&
                          _newlyStampedDay == garden.today);
                  final hPad = qingyaHorizontalPadding(context);

                  Widget buildTabBody() {
                    return switch (_activeTab) {
                      1 => SproutAlmanacTab(
                          garden: garden,
                          skyPhase: activeSkyPhase,
                          onInspectDay: (spec) => _openDayDetail(
                            garden,
                            spec,
                            garden.profile.equippedPot,
                            isToday: spec.day == garden.today,
                          ),
                          onAddVarietyDayToShelf: (spec, variety) =>
                              _handleAddSpecimenToShelf(
                            garden,
                            spec,
                            preferredVariety: variety,
                          ),
                        ),
                      2 => SproutDressingTab(
                          garden: garden,
                          live: live,
                          skyPhaseOverride: _skyPhaseOverride,
                          onSkyPhaseChanged: (phase) =>
                              setState(() => _skyPhaseOverride = phase),
                          onEquipPot: _handleEquipPot,
                          onFeatureBadge: _handleFeatureBadge,
                        ),
                      3 => SproutCalendarTab(
                          garden: garden,
                          months: months,
                          activeMonth: activeMonth,
                          onSelectMonth: (m) =>
                              setState(() => _selectedMonth = m),
                          onSaveNote: _handleSaveNote,
                          onHarvestDay: _handleHarvestDay,
                          onTogglePin: _handleTogglePin,
                          onAddToShelf: (spec) =>
                              _handleAddSpecimenToShelf(garden, spec),
                        ),
                      _ => _buildMainGreenhouseTab(
                          context,
                          garden: garden,
                          live: live,
                          activeSkyPhase: activeSkyPhase,
                          isHarvestedToday: isHarvestedToday,
                        ),
                    };
                  }

                  final contentList = ListView(
                    controller: _scrollCtrl,
                    physics: qingyaScrollPhysics(alwaysScrollable: true),
                    cacheExtent: kQingyaScrollCacheExtent,
                    padding: EdgeInsets.fromLTRB(
                      hPad,
                      wide ? 16 : 12,
                      hPad,
                      wide ? 32 : 40,
                    ),
                    children: [
                      QingyaSharedAxisSwitcher(
                        reverse: _tabReverse,
                        child: KeyedSubtree(
                          key: ValueKey('sprout-tab-$_activeTab'),
                          child: buildTabBody(),
                        ),
                      ),
                    ],
                  );

                  final constrained = Align(
                    alignment: Alignment.topCenter,
                    child: ConstrainedBox(
                      constraints:
                          const BoxConstraints(maxWidth: kQingyaFluidMaxWidth),
                      child: contentList,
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

  Widget _buildMainGreenhouseTab(
    BuildContext context, {
    required SproutGardenSnapshot garden,
    required SproutGrowthState live,
    required GreenhouseSkyPhase activeSkyPhase,
    required bool isHarvestedToday,
  }) {
    final c = context.qingya;
    final summary = garden.summary;
    final todaySpec = garden.todaySpecimen;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        QingyaEntrance(
          index: 0,
          child: RepaintBoundary(
            child: SproutConservatoryHero(
              garden: garden,
              live: live,
              whisper: _resolveHeroWhisper(garden, live),
              isHarvestedToday: isHarvestedToday,
              drawingToday: _drawingToday,
              sealAnimation: _sealStampCtrl,
              skyPhaseOverride: _skyPhaseOverride,
              mistTriggerTick: _mistTriggerTick,
              breezeTriggerTick: _breezeTriggerTick,
              onTapPlant: _triggerPlantBounce,
              onMistPlant: _handleMistPlant,
              onTriggerBreeze: _handleTriggerBreeze,
              onTapCritter: _handleTapCritter,
              onSkyPhaseChanged: (phase) =>
                  setState(() => _skyPhaseOverride = phase),
              onDrawToday: _handleDrawToday,
              onHarvestToday: todaySpec != null
                  ? () => _handleHarvestDay(todaySpec.day, isToday: true)
                  : null,
              onOpenTodayNote: todaySpec != null
                  ? () => _openDayDetail(
                        garden,
                        todaySpec,
                        garden.profile.equippedPot,
                        isToday: true,
                      )
                  : null,
              onTapTraitVariety: (variety) {
                final item = garden.almanac.firstWhere(
                  (a) => a.variety == variety,
                  orElse: () => SproutVarietyProgress(
                    variety: variety,
                    unlocked: false,
                    count: 0,
                  ),
                );
                showSproutSpecimenDetail(
                  context,
                  garden: garden,
                  item: item,
                  skyPhase: activeSkyPhase,
                  onInspectDay: (spec) => _openDayDetail(
                    garden,
                    spec,
                    garden.profile.equippedPot,
                    isToday: spec.day == garden.today,
                  ),
                  onAddToShelf: (spec, v) => _handleAddSpecimenToShelf(
                    garden,
                    spec,
                    preferredVariety: v,
                  ),
                );
              },
            ),
          ),
        ),
        const SizedBox(height: 16),
        QingyaEntrance(
          index: 1,
          child: RepaintBoundary(
            child: SproutShowcaseShelf(
              garden: garden,
              skyPhase: activeSkyPhase,
              breezeTick: _breezeTriggerTick,
              onSaveSlots: _handleSaveShowcaseSlots,
              onInspectSpecimen: (spec, pot) => _openDayDetail(
                garden,
                spec,
                pot,
                isToday: spec.day == garden.today,
              ),
            ),
          ),
        ),
        const SizedBox(height: 16),
        QingyaEntrance(
          index: 2,
          child: MetricStrip(
            items: [
              MetricStripItem(
                label: '累计绽放',
                value: '${summary.totalBlooms} 朵',
                accent: c.done,
                badge: '图鉴 ${garden.unlockedVarietyCount}/${SproutVariety.values.length}',
                badgeColor: c.done,
                badgeBg: c.doneSoft,
                subtext: '${summary.totalActiveDays} 天活跃记录',
                onTap: () => _switchTab(1),
              ),
              MetricStripItem(
                label: '连续活跃',
                value: '${summary.currentStreak} 天',
                accent: c.working,
                subtext: summary.longestStreak > summary.currentStreak
                    ? '最长连击 ${summary.longestStreak} 天'
                    : '保持当下节奏',
                onTap: () => _switchTab(3),
              ),
              MetricStripItem(
                label: '单日最高',
                value: '${summary.bestDayScore} 分',
                accent: c.primary,
                subtext: summary.bestDay.length >= 10
                    ? '高光日 ${summary.bestDay.substring(5)}'
                    : '等待刷新纪录',
                onTap: () => _switchTab(3),
              ),
              MetricStripItem(
                label: summary.treeTitle,
                value: 'Lv.${summary.treeLevel}',
                accent: c.agentPi,
                progress: summary.treeProgress,
                badge:
                    '徽章 ${garden.unlockedBadgeCount}/${SproutBadgeKind.values.length}',
                badgeColor: c.agentPi,
                badgeBg: c.agentPiSoft,
                subtext: summary.nextLevelBlooms > 0
                    ? '距下一阶还差 ${(summary.nextLevelBlooms - summary.totalBlooms).clamp(0, 999)} 朵'
                    : '已达温室最高树龄',
                onTap: () => _switchTab(2),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
