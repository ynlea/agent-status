import 'dart:async';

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
import '../shell/responsive_layout.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/sprout_art.dart';
import '../widgets/common/sprout_draw_ceremony.dart';
import '../widgets/common/sprout_living_stage.dart';
import '../widgets/sprout/sprout_almanac_tab.dart';
import '../widgets/sprout/sprout_botanical_book.dart';
import '../widgets/sprout/sprout_gacha_hall.dart';
import '../widgets/sprout/sprout_game_chrome.dart';
import '../widgets/sprout/sprout_game_scene.dart';
import '../widgets/sprout/sprout_share_card_dialog.dart';
import '../widgets/sprout/sprout_shelf_slot_dialog.dart';

/// 轻芽温室 V5 全屏游戏空间页面：
/// - 整屏为四时段像素级对齐手绘玻璃花房，配左右双侧多层花架与雕花木艺工作台
/// - 点击右下角橘猫唤醒后在石板地上物理踱步巡游，留空藤篮可唤回
/// - 双页皮革手账支持目录翻页、实体书签切章、翻页图鉴、每日任务领券、花器试穿、花期日历与花架摆位
/// - 独立祈愿花亭支持任选卡池查看主题花大海报、剩余抽数与单抽 / 五连抽仪式
class SproutGardenPage extends ConsumerStatefulWidget {
  const SproutGardenPage({super.key, this.managedByShell = false});

  final bool managedByShell;

  @override
  ConsumerState<SproutGardenPage> createState() => _SproutGardenPageState();
}

class _SproutGardenPageState extends ConsumerState<SproutGardenPage>
    with TickerProviderStateMixin {
  SproutBookChapter? _activeBookChapter;
  bool _gachaHallOpen = false;
  String? _claimingQuestId;

  int _tapCount = 0;
  int _mistCount = 0;
  int _mistTriggerTick = 0;
  int _breezeTriggerTick = 0;
  int _critterCount = 0;
  int _catPetTick = 0;
  int _teaTapCount = 0;
  int _terrariumTapCount = 0;
  String? _customWhisper;
  GreenhouseSkyPhase? _skyPhaseOverride;
  DateTime? _selectedMonth;
  String? _newlyStampedDay;
  bool _drawingToday = false;

  late final SproutGardenNotifier _sproutRepo;

  @override
  void initState() {
    super.initState();
    _sproutRepo = ref.read(sproutGardenProvider.notifier);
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
    super.dispose();
  }

  void _openBook(SproutBookChapter chapter) {
    qingyaHapticSelection();
    setState(() {
      _gachaHallOpen = false;
      _activeBookChapter = chapter;
    });
  }

  void _closeBook() {
    if (_activeBookChapter == null) return;
    qingyaHapticSelection();
    setState(() => _activeBookChapter = null);
  }

  void _openGachaHall() {
    qingyaHapticSelection();
    setState(() {
      _activeBookChapter = null;
      _gachaHallOpen = true;
    });
  }

  void _closeGachaHall() {
    if (!_gachaHallOpen) return;
    qingyaHapticSelection();
    setState(() => _gachaHallOpen = false);
  }

  void _cycleSkyPhase() {
    qingyaHapticSelection();
    final next = switch (_skyPhaseOverride) {
      null => GreenhouseSkyPhase.morning,
      GreenhouseSkyPhase.morning => GreenhouseSkyPhase.day,
      GreenhouseSkyPhase.day => GreenhouseSkyPhase.dusk,
      GreenhouseSkyPhase.dusk => GreenhouseSkyPhase.night,
      GreenhouseSkyPhase.night => null,
    };
    const skyNotes = {
      GreenhouseSkyPhase.morning: '玻璃顶泛起柔和晨雾，花房迎来清润朝露。',
      GreenhouseSkyPhase.day: '晴昼天光斜斜照进木花台，叶影清晰透亮。',
      GreenhouseSkyPhase.dusk: '暮色漫过拱形窗棂，整间花房染上暖琥珀光。',
      GreenhouseSkyPhase.night: '夜空星月浮现窗外，桌角黄铜提灯亮起暖晕。',
    };
    setState(() {
      _skyPhaseOverride = next;
      _customWhisper = next == null
          ? '天光已恢复随现实时间自然流转。'
          : skyNotes[next];
    });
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
    final w = MediaQuery.sizeOf(context).width;
    final sideMargin = w > 520 ? (w - 360) / 2 : 16.0;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            message,
            style: const TextStyle(color: Colors.white),
          ),
          backgroundColor: isError
              ? SproutGameColors.waxSealRed
              : SproutGameColors.inkPrimary.withValues(alpha: 0.92),
          behavior: SnackBarBehavior.floating,
          margin: EdgeInsets.fromLTRB(sideMargin, 0, sideMargin, 96),
          duration: const Duration(milliseconds: 2400),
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
      '干花风铃轻响，一阵穿堂微风拂过两侧花架与花枝。',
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
    qingyaHapticSelection();
    setState(() {
      _customWhisper = critterNotes[_critterCount % critterNotes.length];
      _critterCount++;
    });
  }

  void _handlePetCat(String actionHint) {
    qingyaHapticLight();
    setState(() {
      _customWhisper = actionHint;
      _catPetTick++;
    });
  }

  void _handleTapTeaSet() {
    const teaNotes = [
      '青瓷盏里浮着一瓣新花，温热的茶香在木台边轻轻散开。',
      '趁着天光正好品一口花茶，慢看叶尖舒展。',
    ];
    qingyaHapticSelection();
    setState(() {
      _customWhisper = teaNotes[_teaTapCount % teaNotes.length];
      _teaTapCount++;
    });
  }

  void _handleTapTerrarium() {
    const notes = [
      '吊挂玻璃瓶里凝着薄雾，小苔藓在窗边静静冒着绿意。',
      '轻碰一下黄铜生态瓶，玻璃折射出一片柔和天光。',
    ];
    qingyaHapticSelection();
    setState(() {
      _customWhisper = notes[_terrariumTapCount % notes.length];
      _terrariumTapCount++;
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

  Future<void> _handleDrawPoolChanged(SproutDrawPool pool) async {
    try {
      await ref.read(sproutGardenProvider.notifier).setDrawPool(pool);
    } catch (e) {
      _showSnack('切换抽花池失败：$e', isError: true);
    }
  }

  Future<void> _handleFeatureBadge(SproutBadgeKind? badge) async {
    try {
      await ref.read(sproutGardenProvider.notifier).setFeaturedBadge(badge);
      _showSnack(badge == null ? '已取消展示徽章' : '已设为温室展示徽章');
    } catch (e) {
      _showSnack('更新展示徽章失败：$e', isError: true);
    }
  }

  Future<void> _handleSaveShowcaseSlots(List<SproutShowcaseSlot> slots) async {
    try {
      await ref.read(sproutGardenProvider.notifier).updateShowcaseSlots(slots);
      _showSnack(slots.isEmpty ? '已恢复自动精选陈列' : '两侧花架陈列已同步');
    } catch (e) {
      _showSnack('保存花架失败：$e', isError: true);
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

  Future<void> _handleClaimQuest(String questId) async {
    if (_claimingQuestId != null) return;
    setState(() => _claimingQuestId = questId);
    try {
      qingyaHapticLight();
      final res =
          await ref.read(sproutGardenProvider.notifier).claimQuest(questId);
      if (!mounted) return;
      _showSnack(
        '已领取 +${res.rewardTickets} 张花种券（当前共 ${res.garden.lottery.availableDraws} 抽）',
      );
    } catch (e) {
      _showSnack('领取失败：$e', isError: true);
    } finally {
      if (mounted) setState(() => _claimingQuestId = null);
    }
  }

  Future<void> _handleDrawBatch(int count, SproutDrawPool pool) async {
    if (_drawingToday) return;
    setState(() => _drawingToday = true);
    SproutDrawResult? res;
    try {
      qingyaHapticLight();
      res = await ref
          .read(sproutGardenProvider.notifier)
          .drawBatch(count: count, pool: pool);
    } catch (e) {
      _showSnack('祈愿失败：$e', isError: true);
    } finally {
      if (mounted) setState(() => _drawingToday = false);
    }
    if (res == null || !mounted) return;
    _triggerPlantBounce();
    await showDialog<void>(
      context: context,
      useRootNavigator: true,
      barrierColor: Colors.black.withValues(alpha: 0.68),
      builder: (ctx) => SproutDrawCeremonyDialog(
        initialResult: res!,
        pot: res.garden.profile.equippedPot,
        onDrawBatch: (nextCount) async {
          final nextRes = await ref
              .read(sproutGardenProvider.notifier)
              .drawBatch(count: nextCount, pool: pool);
          if (mounted) _triggerPlantBounce();
          return nextRes;
        },
      ),
    );
    if (mounted) {
      setState(() => _breezeTriggerTick++);
    }
  }

  void _openDayDetail(
    SproutGardenSnapshot garden,
    SproutDaySpecimen specimen,
    SproutPot pot, {
    required bool isToday,
  }) {
    unawaited(
      showSproutDaySpecimenDialog(
        context,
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
                Navigator.of(context, rootNavigator: true).pop();
                await _handleAddSpecimenToShelf(garden, specimen);
              }
            : null,
      ),
    );
  }

  void _openShelfSlotDialog(
    SproutGardenSnapshot garden,
    GreenhouseSkyPhase activeSkyPhase,
    int slotIndex,
  ) {
    unawaited(
      showSproutShelfSlotDialog(
        context,
        garden: garden,
        activeSkyPhase: activeSkyPhase,
        initialSlotIndex: slotIndex,
        onSaveShowcaseSlots: _handleSaveShowcaseSlots,
        onInspectDay: (spec, pot) => _openDayDetail(
          garden,
          spec,
          pot,
          isToday: spec.day == garden.today,
        ),
      ),
    );
  }

  void _openShareCard(
    SproutGardenSnapshot garden,
    SproutGrowthState live,
    GreenhouseSkyPhase activeSkyPhase,
  ) {
    unawaited(
      showDialog<void>(
        context: context,
        useRootNavigator: true,
        barrierColor: const Color(0x9A1B110A),
        builder: (ctx) => SproutShareCardDialog(
          garden: garden,
          liveGrowth: live,
          activeSkyPhase: activeSkyPhase,
        ),
      ),
    );
  }

  void _handleMobileBack() {
    if (_gachaHallOpen) {
      _closeGachaHall();
      return;
    }
    if (_activeBookChapter != null) {
      _closeBook();
      return;
    }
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
    return _customWhisper ??
        sproutWhisperText(
          live,
          tapIndex: _tapCount,
          cacheHitRate: garden.todaySpecimen?.cacheHitRate,
          streak: garden.summary.currentStreak,
        );
  }

  @override
  Widget build(BuildContext context) {
    return ShellFreezeConsumer(builder: _buildContent);
  }

  Widget _buildContent(BuildContext context, WidgetRef ref) {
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
    final activeSkyPhase =
        _skyPhaseOverride ?? GreenhouseSkyPhase.fromHour(DateTime.now().hour);

    return Scaffold(
      backgroundColor: const Color(0xFF1F1711),
      body: QingyaFadeSwitcher(
        child: gardenAsync.when(
          loading: () => KeyedSubtree(
            key: const ValueKey('sprout-loading'),
            child: _GreenhouseStateBackdrop(
              skyPhase: activeSkyPhase,
              child: const Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  QingyaPropArt(prop: SproutPropKind.greenhouse, size: 52),
                  SizedBox(height: 12),
                  Text(
                    '正在推开温室玻璃门…',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: SproutGameColors.inkPrimary,
                    ),
                  ),
                ],
              ),
            ),
          ),
          error: (err, _) => KeyedSubtree(
            key: const ValueKey('sprout-error'),
            child: _GreenhouseStateBackdrop(
              skyPhase: activeSkyPhase,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const QingyaPropArt(
                    prop: SproutPropKind.greenhouse,
                    size: 46,
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    '暂时无法读取温室记录',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: SproutGameColors.inkPrimary,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '$err',
                    textAlign: TextAlign.center,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 12,
                      color: SproutGameColors.inkSecondary,
                    ),
                  ),
                  const SizedBox(height: 14),
                  SproutGameButton(
                    label: '重试推门',
                    tone: SproutGameButtonTone.wood,
                    onTap: _refresh,
                  ),
                ],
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
                (_newlyStampedDay != null && _newlyStampedDay == garden.today);

            return KeyedSubtree(
              key: const ValueKey('sprout-game-world'),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // 全屏沉浸游戏花房主舞台
                  SproutGameScene(
                    garden: garden,
                    live: live,
                    activeSkyPhase: activeSkyPhase,
                    skyPhaseOverride: _skyPhaseOverride,
                    whisper: _resolveHeroWhisper(garden, live),
                    isHarvestedToday: isHarvestedToday,
                    drawingToday: _drawingToday,
                    refreshing: gardenAsync.isLoading,
                    showBackButton:
                        !widget.managedByShell || !isWideLayout(context),
                    mistTriggerTick: _mistTriggerTick,
                    breezeTriggerTick: _breezeTriggerTick,
                    catPetTick: _catPetTick,
                    onBack: (!widget.managedByShell || !isWideLayout(context))
                        ? _handleMobileBack
                        : null,
                    onRefresh: _refresh,
                    onTapPlant: _triggerPlantBounce,
                    onMistPlant: _handleMistPlant,
                    onTriggerBreeze: _handleTriggerBreeze,
                    onTapCritter: _handleTapCritter,
                    onPetCat: _handlePetCat,
                    onTapTeaSet: _handleTapTeaSet,
                    onTapTerrarium: _handleTapTerrarium,
                    onCycleSkyPhase: _cycleSkyPhase,
                    onOpenGachaHall: _openGachaHall,
                    onOpenQuests: () => _openBook(SproutBookChapter.quests),
                    onOpenShareCard: () =>
                        _openShareCard(garden, live, activeSkyPhase),
                    onOpenAlmanac: () => _openBook(SproutBookChapter.almanac),
                    onOpenDressing: () => _openBook(SproutBookChapter.dressing),
                    onOpenCalendar: () => _openBook(SproutBookChapter.calendar),
                    onTapShelfSlot: (slotIndex) => _openShelfSlotDialog(
                      garden,
                      activeSkyPhase,
                      slotIndex,
                    ),
                    onOpenDirectory: () =>
                        _openBook(SproutBookChapter.directory),
                  ),

                  // 翻开的双页皮革植物手账书（目录 / 任务 / 图鉴 / 装扮 / 日历）
                  AnimatedSwitcher(
                    duration: QingyaMotion.duration(
                      context,
                      const Duration(milliseconds: 220),
                    ),
                    child: _activeBookChapter == null
                        ? const SizedBox.shrink()
                        : KeyedSubtree(
                            key: const ValueKey('sprout-botanical-book'),
                            child: SproutBotanicalBook(
                              initialChapter: _activeBookChapter!,
                              garden: garden,
                              live: live,
                              activeSkyPhase: activeSkyPhase,
                              skyPhaseOverride: _skyPhaseOverride,
                              months: months,
                              activeMonth: activeMonth,
                              isHarvestedToday: isHarvestedToday,
                              claimingQuestId: _claimingQuestId,
                              onClose: _closeBook,
                              onOpenGachaHall: _openGachaHall,
                              onClaimQuest: _handleClaimQuest,
                              onSelectMonth: (m) =>
                                  setState(() => _selectedMonth = m),
                              onSkyPhaseChanged: (phase) =>
                                  setState(() => _skyPhaseOverride = phase),
                              onEquipPot: _handleEquipPot,
                              onFeatureBadge: _handleFeatureBadge,
                              onSaveNote: _handleSaveNote,
                              onHarvestDay: _handleHarvestDay,
                              onTogglePin: _handleTogglePin,
                              onAddToShelf: (spec, {preferredVariety}) =>
                                  _handleAddSpecimenToShelf(
                                garden,
                                spec,
                                preferredVariety: preferredVariety,
                              ),
                              onInspectDay: (spec, pot) => _openDayDetail(
                                garden,
                                spec,
                                pot,
                                isToday: spec.day == garden.today,
                              ),
                            ),
                          ),
                  ),

                  // 轻芽祈愿花亭（选池大海报 + 剩余抽数 + 单抽 / 五连抽）
                  AnimatedSwitcher(
                    duration: QingyaMotion.duration(
                      context,
                      const Duration(milliseconds: 220),
                    ),
                    child: !_gachaHallOpen
                        ? const SizedBox.shrink()
                        : KeyedSubtree(
                            key: const ValueKey('sprout-gacha-hall'),
                            child: SproutGachaHall(
                              garden: garden,
                              drawing: _drawingToday,
                              onClose: _closeGachaHall,
                              onSelectPool: _handleDrawPoolChanged,
                              onDraw: _handleDrawBatch,
                              onOpenQuests: () =>
                                  _openBook(SproutBookChapter.quests),
                              onInspectVariety: (v) {
                                final item = garden.almanac.firstWhere(
                                  (a) => a.variety == v,
                                  orElse: () => SproutVarietyProgress(
                                    variety: v,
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
                                  onAddToShelf: (spec, variety) =>
                                      _handleAddSpecimenToShelf(
                                    garden,
                                    spec,
                                    preferredVariety: variety,
                                  ),
                                );
                              },
                            ),
                          ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

/// 温室加载 / 离线错误的游戏实景底板（保持纯游戏氛围）。
class _GreenhouseStateBackdrop extends StatelessWidget {
  const _GreenhouseStateBackdrop({
    required this.skyPhase,
    required this.child,
  });

  final GreenhouseSkyPhase skyPhase;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final bg = switch (skyPhase) {
      GreenhouseSkyPhase.morning => SproutSceneBackdrop.morning,
      GreenhouseSkyPhase.day => SproutSceneBackdrop.day,
      GreenhouseSkyPhase.dusk => SproutSceneBackdrop.dusk,
      GreenhouseSkyPhase.night => SproutSceneBackdrop.night,
    };
    return Stack(
      fit: StackFit.expand,
      children: [
        Image.asset(
          bg.assetPath,
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => const ColoredBox(
            color: Color(0xFFE8DCC6),
          ),
        ),
        const ColoredBox(color: Color(0x5A1E150E)),
        Center(
          child: Container(
            constraints: const BoxConstraints(maxWidth: 320),
            margin: const EdgeInsets.all(24),
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 22),
            decoration: BoxDecoration(
              color: SproutGameColors.parchmentElevated.withValues(alpha: 0.94),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: SproutGameColors.woodFrame,
                width: 2,
              ),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x451D1209),
                  blurRadius: 18,
                  offset: Offset(0, 8),
                ),
              ],
            ),
            child: child,
          ),
        ),
      ],
    );
  }
}
