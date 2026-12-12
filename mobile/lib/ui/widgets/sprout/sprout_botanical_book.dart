import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../domain/sprout_garden.dart';
import '../../../domain/sprout_growth.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../common/glass_surface.dart';
import '../common/sprout_art.dart';
import '../common/sprout_living_stage.dart';
import 'sprout_almanac_tab.dart';
import 'sprout_game_chrome.dart';
import 'sprout_theme_tokens.dart';

/// 轻芽温室皮革植物手账的章节目录枚举（花架陈列已移至温室实景花架独立弹窗直接换花换盆）。
enum SproutBookChapter {
  directory('目录', '温室总览', SproutPropKind.greenhouse, Color(0xFF7B573A)),
  quests('任务', '每日任务', SproutPropKind.questScroll, Color(0xFFC47A24)),
  almanac('图鉴', '品种图鉴', SproutPropKind.almanac, Color(0xFF477857)),
  dressing('装扮', '花器徽章', SproutPropKind.potRack, Color(0xFF8C5368)),
  calendar('日历', '花期日历', SproutPropKind.calendarBoard, Color(0xFF4C6F8C));

  const SproutBookChapter(
    this.tabLabel,
    this.fullTitle,
    this.prop,
    this.ribbonColor,
  );

  final String tabLabel;
  final String fullTitle;
  final SproutPropKind prop;
  final Color ribbonColor;
}

/// 轻芽温室 V7 沉浸式双页皮革植物手账书：
/// - 真正按页展示（图鉴双页 8 株分页、装扮右页 6 格大尺寸分页），零滚动条截断
/// - 真实双面内容 3D 书页翻动（带原画羊皮纸纹理、实时双面内容、真实光照折痕与扫掠投影）
/// - 大幅放大花卉（108px+）、花盆与徽章（90px+）手绘展示尺寸，装扮试穿窗融入实景玻璃花房背景
/// - 严格避让书页四角枝叶花纹，彻底精简无意义说明文字
class SproutBotanicalBook extends StatefulWidget {
  const SproutBotanicalBook({
    super.key,
    required this.initialChapter,
    required this.garden,
    required this.live,
    required this.activeSkyPhase,
    required this.skyPhaseOverride,
    required this.months,
    required this.activeMonth,
    required this.isHarvestedToday,
    required this.claimingQuestId,
    required this.onClose,
    required this.onOpenGachaHall,
    required this.onClaimQuest,
    required this.onSelectMonth,
    required this.onSkyPhaseChanged,
    required this.onEquipPot,
    required this.onFeatureBadge,
    required this.onSaveNote,
    required this.onHarvestDay,
    required this.onTogglePin,
    required this.onAddToShelf,
    required this.onInspectDay,
  });

  final SproutBookChapter initialChapter;
  final SproutGardenSnapshot garden;
  final SproutGrowthState live;
  final GreenhouseSkyPhase activeSkyPhase;
  final GreenhouseSkyPhase? skyPhaseOverride;
  final List<DateTime> months;
  final DateTime activeMonth;
  final bool isHarvestedToday;
  final String? claimingQuestId;
  final VoidCallback onClose;
  final VoidCallback onOpenGachaHall;
  final Future<void> Function(String questId) onClaimQuest;
  final ValueChanged<DateTime> onSelectMonth;
  final ValueChanged<GreenhouseSkyPhase?> onSkyPhaseChanged;
  final Future<void> Function(SproutPot pot) onEquipPot;
  final Future<void> Function(SproutBadgeKind? badge) onFeatureBadge;
  final Future<void> Function(String day, String note) onSaveNote;
  final Future<void> Function(String day, {bool isToday}) onHarvestDay;
  final Future<void> Function(String day, bool pinned) onTogglePin;
  final Future<void> Function(
    SproutDaySpecimen specimen, {
    SproutVariety? preferredVariety,
  }) onAddToShelf;
  final void Function(SproutDaySpecimen specimen, SproutPot pot) onInspectDay;

  @override
  State<SproutBotanicalBook> createState() => _SproutBotanicalBookState();
}

enum _AlmanacFilter { all, unlocked, locked, legendary }

enum _CalendarFilter { all, blooms, noted }

/// 不可变双页手账快照（供真实双面 3D 翻页动画同时渲染离场旧页与进场新页）。
class _BookSpreadState {
  const _BookSpreadState({
    required this.chapter,
    required this.almanacTheme,
    required this.almanacFilter,
    required this.almanacPage,
    required this.dressingShowBadges,
    required this.dressingTheme,
    required this.dressingPage,
    required this.calendarFilter,
    required this.selectedCalendarDay,
    required this.selectedDrawIndex,
    required this.activeMonth,
  });

  final SproutBookChapter chapter;
  final SproutTheme? almanacTheme;
  final _AlmanacFilter almanacFilter;
  final int almanacPage;
  final bool dressingShowBadges;
  final SproutTheme? dressingTheme;
  final int dressingPage;
  final _CalendarFilter calendarFilter;
  final String? selectedCalendarDay;
  final int selectedDrawIndex;
  final DateTime activeMonth;

  _BookSpreadState copyWith({
    SproutBookChapter? chapter,
    SproutTheme? almanacTheme,
    bool clearAlmanacTheme = false,
    _AlmanacFilter? almanacFilter,
    int? almanacPage,
    bool? dressingShowBadges,
    SproutTheme? dressingTheme,
    bool clearDressingTheme = false,
    int? dressingPage,
    _CalendarFilter? calendarFilter,
    String? selectedCalendarDay,
    int? selectedDrawIndex,
    DateTime? activeMonth,
  }) {
    return _BookSpreadState(
      chapter: chapter ?? this.chapter,
      almanacTheme:
          clearAlmanacTheme ? null : (almanacTheme ?? this.almanacTheme),
      almanacFilter: almanacFilter ?? this.almanacFilter,
      almanacPage: almanacPage ?? this.almanacPage,
      dressingShowBadges: dressingShowBadges ?? this.dressingShowBadges,
      dressingTheme:
          clearDressingTheme ? null : (dressingTheme ?? this.dressingTheme),
      dressingPage: dressingPage ?? this.dressingPage,
      calendarFilter: calendarFilter ?? this.calendarFilter,
      selectedCalendarDay: selectedCalendarDay ?? this.selectedCalendarDay,
      selectedDrawIndex: selectedDrawIndex ?? this.selectedDrawIndex,
      activeMonth: activeMonth ?? this.activeMonth,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is _BookSpreadState &&
        other.chapter == chapter &&
        other.almanacTheme == almanacTheme &&
        other.almanacFilter == almanacFilter &&
        other.almanacPage == almanacPage &&
        other.dressingShowBadges == dressingShowBadges &&
        other.dressingTheme == dressingTheme &&
        other.dressingPage == dressingPage &&
        other.calendarFilter == calendarFilter &&
        other.selectedCalendarDay == selectedCalendarDay &&
        other.selectedDrawIndex == selectedDrawIndex &&
        other.activeMonth.year == activeMonth.year &&
        other.activeMonth.month == activeMonth.month;
  }

  @override
  int get hashCode => Object.hash(
        chapter,
        almanacTheme,
        almanacFilter,
        almanacPage,
        dressingShowBadges,
        dressingTheme,
        dressingPage,
        calendarFilter,
        selectedCalendarDay,
        selectedDrawIndex,
        activeMonth.year,
        activeMonth.month,
      );
}

class _SproutBotanicalBookState extends State<SproutBotanicalBook>
    with SingleTickerProviderStateMixin {
  late _BookSpreadState _spread;
  _BookSpreadState? _fromSpread;
  late final AnimationController _pageFlipCtrl;
  bool _flipForward = true;

  final TextEditingController _noteCtrl = TextEditingController();
  bool _savingNote = false;

  @override
  void initState() {
    super.initState();
    _spread = _BookSpreadState(
      chapter: widget.initialChapter,
      almanacTheme: null,
      almanacFilter: _AlmanacFilter.all,
      almanacPage: 0,
      dressingShowBadges: false,
      dressingTheme: null,
      dressingPage: 0,
      calendarFilter: _CalendarFilter.all,
      selectedCalendarDay: widget.garden.today,
      selectedDrawIndex: 0,
      activeMonth: widget.activeMonth,
    );
    _pageFlipCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 520),
      value: 1.0,
    )..addStatusListener((status) {
        if (status == AnimationStatus.completed &&
            _fromSpread != null &&
            mounted) {
          setState(() => _fromSpread = null);
        }
      });
    _syncNoteControllerForDay(_spread.selectedCalendarDay);
  }

  @override
  void didUpdateWidget(covariant SproutBotanicalBook oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialChapter != widget.initialChapter) {
      _fromSpread = null;
      _pageFlipCtrl.value = 1.0;
      _spread = _spread.copyWith(chapter: widget.initialChapter);
    }
    if (oldWidget.activeMonth.year != widget.activeMonth.year ||
        oldWidget.activeMonth.month != widget.activeMonth.month) {
      final forward = widget.activeMonth.isAfter(_spread.activeMonth);
      final next = _spread.copyWith(activeMonth: widget.activeMonth);
      if (_spread.chapter == SproutBookChapter.calendar &&
          !QingyaMotion.isReducedNow(context)) {
        _fromSpread = _spread;
        _spread = next;
        _flipForward = forward;
        unawaited(_pageFlipCtrl.forward(from: 0.0));
      } else {
        _spread = next;
      }
    }
  }

  @override
  void dispose() {
    _pageFlipCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  void _commitSpread(
    _BookSpreadState next, {
    bool animateFlip = false,
    bool forward = true,
  }) {
    if (next == _spread) return;
    final reduced = QingyaMotion.isReducedNow(context);
    if (animateFlip && !reduced) {
      setState(() {
        _fromSpread = _spread;
        _spread = next;
        _flipForward = forward;
      });
      unawaited(_pageFlipCtrl.forward(from: 0.0));
    } else {
      setState(() {
        _fromSpread = null;
        _spread = next;
      });
      _pageFlipCtrl.value = 1.0;
    }
  }

  void _flipTo(SproutBookChapter next) {
    if (_spread.chapter == next) return;
    qingyaHapticSelection();
    _commitSpread(
      _spread.copyWith(chapter: next),
      animateFlip: true,
      forward: next.index >= _spread.chapter.index,
    );
  }

  void _turnAlmanacPage(int nextPage) {
    if (nextPage == _spread.almanacPage) return;
    qingyaHapticSelection();
    _commitSpread(
      _spread.copyWith(almanacPage: nextPage),
      animateFlip: true,
      forward: nextPage > _spread.almanacPage,
    );
  }

  void _turnDressingPage(int nextPage) {
    if (nextPage == _spread.dressingPage) return;
    qingyaHapticSelection();
    _commitSpread(
      _spread.copyWith(dressingPage: nextPage),
      animateFlip: true,
      forward: nextPage > _spread.dressingPage,
    );
  }

  void _switchDressingTab(bool showBadges) {
    if (showBadges == _spread.dressingShowBadges) return;
    qingyaHapticSelection();
    _commitSpread(
      _spread.copyWith(dressingShowBadges: showBadges, dressingPage: 0),
      animateFlip: true,
      forward: showBadges,
    );
  }

  void _syncNoteControllerForDay(String? day) {
    final spec = _specimenByDay(day);
    final text = spec?.note ?? '';
    if (_noteCtrl.text != text) {
      _noteCtrl.text = text;
    }
  }

  SproutDaySpecimen? _specimenByDay(String? day) {
    if (day == null || day.isEmpty) return widget.garden.todaySpecimen;
    for (final d in widget.garden.days) {
      if (d.day == day) return d;
    }
    return widget.garden.todaySpecimen;
  }

  SproutSceneBackdrop _backdropFor(GreenhouseSkyPhase phase) => switch (phase) {
        GreenhouseSkyPhase.morning => SproutSceneBackdrop.morning,
        GreenhouseSkyPhase.day => SproutSceneBackdrop.day,
        GreenhouseSkyPhase.dusk => SproutSceneBackdrop.dusk,
        GreenhouseSkyPhase.night => SproutSceneBackdrop.night,
      };

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final safePad = MediaQuery.paddingOf(context);
    final availW = math.max(280.0, size.width - safePad.horizontal);
    final availH = math.max(380.0, size.height - safePad.vertical);
    final wide = size.width >= 840;
    final reduced = QingyaMotion.isReduced(context);
    final claimable = widget.garden.claimableQuestCount;

    final tabExtraW = wide ? 56.0 : 0.0;
    final topExtraH = wide ? 12.0 : 0.0;
    final bookW = wide
        ? math.min(availW - 96, 1100.0)
        : math.min(availW - 16, 520.0);
    final bookH = wide
        ? math.min(availH - 44, 736.0)
        : math.min(availH - 20, 780.0);

    // 宽屏严格避让双页皮革边角、底缘书页叠层与四角枝叶花纹；手机竖屏改用专属口袋精装皮革手账框
    final pagePad = wide
        ? EdgeInsets.fromLTRB(
            (bookW * 0.104).clamp(62.0, 114.0),
            (bookH * 0.130).clamp(56.0, 96.0),
            (bookW * 0.104).clamp(62.0, 114.0),
            (bookH * 0.150).clamp(62.0, 112.0),
          )
        : EdgeInsets.zero;
    final spineGap = wide ? (bookW * 0.068).clamp(44.0, 74.0) : 0.0;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): widget.onClose,
      },
      child: Focus(
        autofocus: true,
        child: Stack(
          fit: StackFit.expand,
          children: [
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onClose,
              child: reduced
                  ? const ColoredBox(color: Color(0xA61D140D))
                  : BackdropFilter(
                      filter: ImageFilter.blur(sigmaX: 4.5, sigmaY: 4.5),
                      child: const ColoredBox(color: Color(0x941D140D)),
                    ),
            ),
            SafeArea(
              child: Center(
                child: SizedBox(
                  width: bookW + tabExtraW,
                  height: bookH + topExtraH,
                  child: Theme(
                    data: sproutParchmentTheme(),
                    child: wide
                        ? Stack(
                            children: [
                              // 宽屏右侧延伸出的实体彩色书签目录标签
                              Positioned(
                                top: topExtraH + bookH * 0.13,
                                left: bookW - 8,
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    for (final ch in SproutBookChapter.values) ...[
                                      _BookmarkRibbonTab(
                                        chapter: ch,
                                        selected: ch == _spread.chapter,
                                        badgeCount: ch == SproutBookChapter.quests
                                            ? claimable
                                            : 0,
                                        onTap: () => _flipTo(ch),
                                      ),
                                      const SizedBox(height: 6),
                                    ],
                                  ],
                                ),
                              ),

                              // 手绘双页皮革书体 + 真实双面内容 3D 翻页动效层
                              Positioned(
                                top: topExtraH,
                                left: 0,
                                width: bookW,
                                height: bookH,
                                child: Stack(
                                  clipBehavior: Clip.none,
                                  children: [
                                    Positioned.fill(
                                      child: Image.asset(
                                        SproutGameUiSkin.journalSpread.assetPath,
                                        fit: BoxFit.fill,
                                        filterQuality: FilterQuality.medium,
                                        errorBuilder: (_, __, ___) =>
                                            DecoratedBox(
                                          decoration: BoxDecoration(
                                            color: SproutGameColors.parchment,
                                            borderRadius:
                                                BorderRadius.circular(18),
                                            border: Border.all(
                                              color: SproutGameColors.woodFrame,
                                              width: 4,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    if (!reduced && _fromSpread != null)
                                      Positioned.fill(
                                        child: _Book3DPageFlipStage(
                                          animation: _pageFlipCtrl,
                                          forward: _flipForward,
                                          bookW: bookW,
                                          bookH: bookH,
                                          pagePad: pagePad,
                                          spineGap: spineGap,
                                          fromLeft: RepaintBoundary(
                                            child: _buildLeftPage(
                                              context,
                                              _fromSpread!,
                                              isSnapshot: true,
                                            ),
                                          ),
                                          fromRight: RepaintBoundary(
                                            child: _buildRightPage(
                                              context,
                                              _fromSpread!,
                                              isSnapshot: true,
                                            ),
                                          ),
                                          toLeft: RepaintBoundary(
                                            child: _buildLeftPage(
                                              context,
                                              _spread,
                                              isSnapshot: true,
                                            ),
                                          ),
                                          toRight: RepaintBoundary(
                                            child: _buildRightPage(
                                              context,
                                              _spread,
                                              isSnapshot: true,
                                            ),
                                          ),
                                        ),
                                      )
                                    else
                                      Positioned.fill(
                                        child: Padding(
                                          padding: pagePad,
                                          child: Row(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.stretch,
                                            children: [
                                              Expanded(
                                                child: _buildLeftPage(
                                                  context,
                                                  _spread,
                                                ),
                                              ),
                                              SizedBox(width: spineGap),
                                              Expanded(
                                                child: _buildRightPage(
                                                  context,
                                                  _spread,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),

                              // 右上角火漆关闭印章
                              Positioned(
                                top: 2,
                                left: bookW - 26,
                                child: SproutWaxSealCloseButton(
                                  tooltip: '合上温室手账',
                                  onTap: widget.onClose,
                                ),
                              ),
                            ],
                          )
                        : _buildCompactMobileJournal(
                            context,
                            claimable: claimable,
                          ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 手机竖屏专属口袋精装皮革手账：
  /// 彻底告别拉伸变形的木框贴图与文字压框，采用精致胡桃木镶金外框 + 顶置装订章节分栏 + 宽敞清晰羊皮纸单页。
  Widget _buildCompactMobileJournal(
    BuildContext context, {
    required int claimable,
  }) {
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 10, right: 6, left: 6, bottom: 4),
          child: Container(
            padding: const EdgeInsets.all(5),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(22),
              gradient: const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Color(0xFF5E3E26),
                  Color(0xFF3A2416),
                  Color(0xFF28180E),
                ],
              ),
              border: Border.all(
                color: SproutGameColors.brassGold,
                width: 1.8,
              ),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x88150B05),
                  blurRadius: 26,
                  offset: Offset(0, 12),
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(17),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // 顶部精装皮革装订栏（内嵌章节页签，右侧预留火漆关闭印章空间，绝不压字）
                  Container(
                    padding: const EdgeInsets.fromLTRB(10, 10, 36, 9),
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Color(0xFF4B311F), Color(0xFF362215)],
                      ),
                      border: Border(
                        bottom: BorderSide(
                          color: Color(0x88D4A359),
                          width: 1.1,
                        ),
                      ),
                    ),
                    child: _buildCompactChapterStrip(claimable),
                  ),
                  // 宽敞干净的暖羊皮纸手账正文区
                  Expanded(
                    child: Container(
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            Color(0xFFFDF8EC),
                            Color(0xFFF6ECDA),
                          ],
                        ),
                      ),
                      child: AnimatedSwitcher(
                        duration: QingyaMotion.duration(
                          context,
                          const Duration(milliseconds: 200),
                        ),
                        child: SingleChildScrollView(
                          key: ValueKey('mobile-${_spread.chapter.name}'),
                          padding: const EdgeInsets.fromLTRB(14, 14, 14, 18),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              _buildLeftPage(
                                context,
                                _spread,
                                compact: true,
                              ),
                              const SizedBox(height: 16),
                              const _ParchmentHairline(),
                              const SizedBox(height: 16),
                              _buildRightPage(
                                context,
                                _spread,
                                compact: true,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        // 右上角压纹火漆关闭印章
        Positioned(
          top: 0,
          right: 0,
          child: SproutWaxSealCloseButton(
            tooltip: '合上温室手账',
            onTap: widget.onClose,
          ),
        ),
      ],
    );
  }

  Widget _buildCompactChapterStrip(int claimable) {
    return Row(
      children: [
        for (var i = 0; i < SproutBookChapter.values.length; i++) ...[
          if (i > 0) const SizedBox(width: 4),
          Expanded(
            child: _CompactJournalTab(
              chapter: SproutBookChapter.values[i],
              selected: SproutBookChapter.values[i] == _spread.chapter,
              badgeCount: SproutBookChapter.values[i] == SproutBookChapter.quests
                  ? claimable
                  : 0,
              onTap: () => _flipTo(SproutBookChapter.values[i]),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildLeftPage(
    BuildContext context,
    _BookSpreadState spread, {
    bool compact = false,
    bool isSnapshot = false,
  }) =>
      switch (spread.chapter) {
        SproutBookChapter.directory => _buildDirectoryLeftPage(compact),
        SproutBookChapter.quests => _buildQuestsLeftPage(compact),
        SproutBookChapter.almanac => _buildAlmanacLeftPage(spread, compact),
        SproutBookChapter.dressing => _buildDressingLeftPage(compact),
        SproutBookChapter.calendar => _buildCalendarLeftPage(spread, compact),
      };

  Widget _buildRightPage(
    BuildContext context,
    _BookSpreadState spread, {
    bool compact = false,
    bool isSnapshot = false,
  }) =>
      switch (spread.chapter) {
        SproutBookChapter.directory => _buildDirectoryRightPage(compact),
        SproutBookChapter.quests => _buildQuestsRightPage(compact),
        SproutBookChapter.almanac => _buildAlmanacRightPage(spread, compact),
        SproutBookChapter.dressing => _buildDressingRightPage(spread, compact),
        SproutBookChapter.calendar => _buildCalendarRightPage(
            spread,
            compact,
            isSnapshot: isSnapshot,
          ),
      };

  // ═══════════════════════════════════════════════════════════════════════
  // 第 1 章：目录与温室总览（Directory）
  // ═══════════════════════════════════════════════════════════════════════

  Widget _buildDirectoryLeftPage(bool compact) {
    final g = widget.garden;
    final summary = g.summary;
    final effectiveScore =
        math.max(widget.live.score, g.todaySpecimen?.score ?? 0);
    final remainBlooms = summary.nextLevelBlooms > 0
        ? (summary.nextLevelBlooms - summary.totalBlooms).clamp(0, 999)
        : 0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _PageHeader(
          prop: SproutPropKind.greenhouse,
          title: '轻芽温室手账',
          trailingText: 'Lv.${summary.treeLevel}',
        ),
        const SizedBox(height: 14),
        Row(
          children: [
            Flexible(
              child: Text(
                summary.treeTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w800,
                  color: SproutGameColors.inkPrimary,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                summary.nextLevelBlooms > 0 ? '差 $remainBlooms 朵进阶' : '已满阶',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.end,
                style: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: SproutGameColors.inkSecondary,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 7),
        ClipRRect(
          borderRadius: BorderRadius.circular(99),
          child: LinearProgressIndicator(
            value: summary.treeProgress.clamp(0.0, 1.0),
            minHeight: 7,
            backgroundColor: SproutGameColors.woodFrame.withValues(alpha: 0.16),
            color: SproutGameColors.botanicalGreen,
          ),
        ),
        const SizedBox(height: 18),
        const _ParchmentHairline(),
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(
              child: _InkedStatBlock(
                label: '累计绽放',
                value: '${summary.totalBlooms} 朵',
                sub: '${g.unlockedVarietyCount}/${SproutVariety.values.length} 种',
                accent: SproutGameColors.botanicalGreen,
              ),
            ),
            Container(
              width: 1,
              height: 52,
              color: SproutGameColors.woodFrame.withValues(alpha: 0.20),
            ),
            Expanded(
              child: _InkedStatBlock(
                label: '连续活跃',
                value: '${summary.currentStreak} 天',
                sub: '最长 ${summary.longestStreak} 天',
                accent: SproutGameColors.botanicalAmber,
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        const _ParchmentHairline(),
        const SizedBox(height: 14),
        Row(
          children: [
            Expanded(
              child: _InkedStatBlock(
                label: '今日成长',
                value: '$effectiveScore 分',
                sub: '峰值 ${summary.bestDayScore} 分',
                accent: SproutGameColors.inkPrimary,
              ),
            ),
            Container(
              width: 1,
              height: 52,
              color: SproutGameColors.woodFrame.withValues(alpha: 0.20),
            ),
            Expanded(
              child: _InkedStatBlock(
                label: '剩余可抽',
                value: '${g.lottery.availableDraws} 抽',
                sub: '花种券 ${g.lottery.ticketBalance} 张',
                accent: const Color(0xFFB55B24),
              ),
            ),
          ],
        ),
        if (!compact) const Spacer() else const SizedBox(height: 16),
        SproutGameButton(
          label: '前往祈愿花亭（余 ${g.lottery.availableDraws} 抽）',
          prop: SproutPropKind.wishTicket,
          tone: SproutGameButtonTone.gold,
          expand: true,
          onTap: widget.onOpenGachaHall,
        ),
      ],
    );
  }

  Widget _buildDirectoryRightPage(bool compact) {
    final g = widget.garden;
    final claimable = g.claimableQuestCount;
    final items = [
      (
        chapter: SproutBookChapter.quests,
        title: '壹 · 每日任务',
        badge: claimable > 0 ? '+$claimable 可领' : '${g.lottery.ticketBalance} 券',
      ),
      (
        chapter: SproutBookChapter.almanac,
        title: '贰 · 温室品种图鉴',
        badge: '${g.unlockedVarietyCount}/${SproutVariety.values.length}',
      ),
      (
        chapter: SproutBookChapter.dressing,
        title: '叁 · 花器与荣誉徽章',
        badge:
            '${g.pots.where((p) => p.unlocked).length}/${SproutPot.values.length}',
      ),
      (
        chapter: SproutBookChapter.calendar,
        title: '肆 · 花期手账日历',
        badge: '${g.summary.totalActiveDays} 天',
      ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _PageHeader(
          prop: SproutPropKind.almanac,
          title: '手账章节目录',
        ),
        const SizedBox(height: 14),
        for (var i = 0; i < items.length; i++) ...[
          _DirectoryRow(
            prop: items[i].chapter.prop,
            title: items[i].title,
            badge: items[i].badge,
            accent: items[i].chapter.ribbonColor,
            onTap: () => _flipTo(items[i].chapter),
          ),
          if (i < items.length - 1) const _ParchmentHairline(verticalPad: 6),
        ],
      ],
    );
  }

  // ═══════════════════════════════════════════════════════════════════════
  // 第 2 章：每日任务与今日成长（Quests & Growth）
  // ═══════════════════════════════════════════════════════════════════════

  Widget _buildQuestsLeftPage(bool compact) {
    final g = widget.garden;
    final quests = g.dailyQuests;
    final available = g.lottery.availableDraws;
    final tickets = g.lottery.ticketBalance;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _PageHeader(
          prop: SproutPropKind.questScroll,
          title: '每日任务 · 攒券抽花',
          trailingText: '券 $tickets',
        ),
        const SizedBox(height: 10),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: const Color(0x18C47A24),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: SproutGameColors.brassGold.withValues(alpha: 0.48),
            ),
          ),
          child: Row(
            children: [
              const QingyaPropArt(prop: SproutPropKind.wishTicket, size: 22),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  '花种券 $tickets · 共可抽 $available 次',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: SproutGameColors.inkPrimary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              SproutGameButton(
                label: '去抽卡',
                tone: SproutGameButtonTone.gold,
                compact: true,
                onTap: widget.onOpenGachaHall,
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        for (var i = 0; i < quests.length; i++) ...[
          _QuestInkedRow(
            quest: quests[i],
            claiming: widget.claimingQuestId == quests[i].id,
            onClaim: quests[i].canClaim
                ? () => widget.onClaimQuest(quests[i].id)
                : null,
            onGoNote: quests[i].id == 'daily_care_note' && !quests[i].completed
                ? () => _flipTo(SproutBookChapter.calendar)
                : null,
          ),
          if (i < quests.length - 1) const _ParchmentHairline(verticalPad: 6),
        ],
      ],
    );
  }

  Widget _buildQuestsRightPage(bool compact) {
    final g = widget.garden;
    final live = widget.live;
    final lot = g.lottery;
    final todaySpec = g.todaySpecimen;
    final score = math.max(live.score, todaySpec?.score ?? 0);
    final drawnVariety = lot.todayVariety ?? todaySpec?.variety;
    final drawnToday = lot.drawnToday ||
        (todaySpec?.isBloom == true && drawnVariety != null);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _PageHeader(
          prop: SproutPropKind.seedJar,
          title: '今日花茎',
          trailingText: '$score 分',
        ),
        const SizedBox(height: 10),
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Container(
              width: 118,
              height: 118,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: const Color(0x165E8A67),
                border: Border.all(
                  color: SproutGameColors.woodFrame.withValues(alpha: 0.28),
                ),
              ),
              alignment: Alignment.center,
              child: QingyaPottedSprout(
                stage: live.stage,
                variety: live.variety,
                pot: g.profile.equippedPot,
                mood: live.mood,
                size: 108,
                animate: false,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    drawnToday && drawnVariety != null
                        ? drawnVariety.labelZh
                        : live.displayTitle,
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w800,
                      color: SproutGameColors.inkPrimary,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '免费 ${math.min(lot.todayDrawsUsed, lot.maxDrawsPerDay)}/${lot.maxDrawsPerDay} 抽',
                    style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: SproutGameColors.inkSecondary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      if (drawnToday &&
                          !widget.isHarvestedToday &&
                          todaySpec != null)
                        SproutGameButton(
                          label: '盖章收录',
                          prop: SproutPropKind.harvestSeal,
                          tone: SproutGameButtonTone.sage,
                          compact: true,
                          onTap: () => widget.onHarvestDay(
                            todaySpec.day,
                            isToday: true,
                          ),
                        ),
                      SproutGameButton(
                        label: '写今日手记',
                        icon: Icons.edit_note_rounded,
                        tone: SproutGameButtonTone.parchment,
                        compact: true,
                        onTap: () {
                          qingyaHapticSelection();
                          _syncNoteControllerForDay(g.today);
                          _commitSpread(
                            _spread.copyWith(
                              chapter: SproutBookChapter.calendar,
                              selectedCalendarDay: g.today,
                              selectedDrawIndex: 0,
                            ),
                            animateFlip: true,
                            forward: SproutBookChapter.calendar.index >=
                                _spread.chapter.index,
                          );
                        },
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        const _ParchmentHairline(),
        const SizedBox(height: 12),
        Row(
          children: [
            for (var slot = 1; slot <= 3; slot++) ...[
              if (slot > 1) const SizedBox(width: 8),
              Expanded(
                child: _GrowthMilestoneNode(
                  slot: slot,
                  threshold: sproutThresholdForSlot(slot),
                  score: score,
                  drawn: lot.todayDraws.length >= slot,
                  variety: lot.todayDraws.length >= slot
                      ? lot.todayDraws[slot - 1].variety
                      : null,
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 14),
        const _ParchmentHairline(),
        const SizedBox(height: 12),
        Row(
          children: [
            const Flexible(
              child: Text(
                '15 抽典藏保底',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: SproutGameColors.inkPrimary,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                '${lot.pityCount}/${lot.pityTarget} · 差${lot.remainingToPity}抽',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.end,
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: SproutGameColors.botanicalAmber,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        ClipRRect(
          borderRadius: BorderRadius.circular(99),
          child: LinearProgressIndicator(
            value: lot.pityProgress,
            minHeight: 6,
            backgroundColor: SproutGameColors.woodFrame.withValues(alpha: 0.16),
            color: SproutGameColors.botanicalAmber,
          ),
        ),
        if (g.todayForecast.traits.isNotEmpty) ...[
          const SizedBox(height: 12),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final tr in g.todayForecast.traits.take(4))
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: tr.qualified
                        ? const Color(0x1D477857)
                        : const Color(0x0E6B5342),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: tr.qualified
                          ? SproutGameColors.botanicalGreen
                              .withValues(alpha: 0.45)
                          : SproutGameColors.woodFrame.withValues(alpha: 0.22),
                    ),
                  ),
                  child: Text(
                    '${tr.variety.labelZh} · ${tr.labelZh}${tr.qualified ? ' ↑' : ''}',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: tr.qualified
                          ? SproutGameColors.botanicalGreen
                          : SproutGameColors.inkSecondary,
                    ),
                  ),
                ),
            ],
          ),
        ],
      ],
    );
  }

  // ═══════════════════════════════════════════════════════════════════════
  // 第 3 章：大尺寸分页双页品种图鉴（Almanac — 108px+ 大图！）
  // ═══════════════════════════════════════════════════════════════════════

  List<SproutVarietyProgress> _filteredAlmanac(_BookSpreadState spread) {
    final all = widget.garden.almanac;
    return [
      for (final item in all)
        if ((spread.almanacTheme == null ||
                item.variety.theme == spread.almanacTheme) &&
            switch (spread.almanacFilter) {
              _AlmanacFilter.all => true,
              _AlmanacFilter.unlocked => item.unlocked,
              _AlmanacFilter.locked => !item.unlocked,
              _AlmanacFilter.legendary => item.variety.isLegendary,
            })
          item,
    ];
  }

  Widget _buildAlmanacLeftPage(_BookSpreadState spread, bool compact) {
    final list = _filteredAlmanac(spread);
    const perSpread = 8;
    final totalPages = math.max(1, (list.length / perSpread).ceil());
    final page = spread.almanacPage.clamp(0, totalPages - 1);
    final start = page * perSpread;
    final leftItems = list.skip(start).take(4).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _PageHeader(
          prop: SproutPropKind.almanac,
          title: '温室品种图鉴',
          trailingText:
              '${widget.garden.unlockedVarietyCount}/${SproutVariety.values.length}',
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 5,
          runSpacing: 5,
          children: [
            SproutGameRibbonChip(
              label: '全部主题',
              selected: spread.almanacTheme == null,
              onTap: () => _commitSpread(
                _spread.copyWith(clearAlmanacTheme: true, almanacPage: 0),
              ),
            ),
            SproutGameRibbonChip(
              label: '中国传统花',
              selected: spread.almanacTheme == SproutTheme.cnTraditional,
              accent: const Color(0xFFB5493E),
              onTap: () => _commitSpread(
                _spread.copyWith(
                  almanacTheme: SproutTheme.cnTraditional,
                  almanacPage: 0,
                ),
              ),
            ),
            SproutGameRibbonChip(
              label: '轻芽经典',
              selected: spread.almanacTheme == SproutTheme.classic,
              accent: SproutGameColors.botanicalGreen,
              onTap: () => _commitSpread(
                _spread.copyWith(
                  almanacTheme: SproutTheme.classic,
                  almanacPage: 0,
                ),
              ),
            ),
            SproutGameRibbonChip(
              label: '已解锁',
              selected: spread.almanacFilter == _AlmanacFilter.unlocked,
              onTap: () => _commitSpread(
                _spread.copyWith(
                  almanacFilter:
                      _spread.almanacFilter == _AlmanacFilter.unlocked
                          ? _AlmanacFilter.all
                          : _AlmanacFilter.unlocked,
                  almanacPage: 0,
                ),
              ),
            ),
            SproutGameRibbonChip(
              label: '传说',
              selected: spread.almanacFilter == _AlmanacFilter.legendary,
              accent: SproutGameColors.botanicalAmber,
              onTap: () => _commitSpread(
                _spread.copyWith(
                  almanacFilter:
                      _spread.almanacFilter == _AlmanacFilter.legendary
                          ? _AlmanacFilter.all
                          : _AlmanacFilter.legendary,
                  almanacPage: 0,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (leftItems.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 28),
            child: Center(
              child: Text(
                '暂无对应品种',
                style: TextStyle(
                  fontSize: 12.5,
                  color: SproutGameColors.inkMuted,
                ),
              ),
            ),
          )
        else if (compact)
          _buildAlmanac2x2Grid(leftItems, compact: true)
        else
          Expanded(child: _buildAlmanac2x2Grid(leftItems, compact: false)),
        if (!compact) ...[
          const SizedBox(height: 8),
          Row(
            children: [
              SproutGameButton(
                label: '‹ 上一页',
                tone: SproutGameButtonTone.parchment,
                compact: true,
                onTap: page > 0 ? () => _turnAlmanacPage(page - 1) : null,
              ),
              const Spacer(),
              Text(
                'P.${page * 2 + 1}',
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: SproutGameColors.inkMuted,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildAlmanacRightPage(_BookSpreadState spread, bool compact) {
    final list = _filteredAlmanac(spread);
    const perSpread = 8;
    final totalPages = math.max(1, (list.length / perSpread).ceil());
    final page = spread.almanacPage.clamp(0, totalPages - 1);
    final start = page * perSpread;
    final rightItems = list.skip(start + 4).take(4).toList();
    final legendaryUnlocked = widget.garden.almanac
        .where((e) => e.unlocked && e.variety.isLegendary)
        .length;
    final legendaryTotal =
        SproutVariety.values.where((v) => v.isLegendary).length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!compact) ...[
          Row(
            children: [
              Text(
                '第 ${page + 1} / $totalPages 跨页',
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  color: SproutGameColors.inkSecondary,
                  fontFeatures: kTabularFigures,
                ),
              ),
              const Spacer(),
              Text(
                '传说 $legendaryUnlocked/$legendaryTotal',
                style: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w800,
                  color: SproutGameColors.botanicalAmber,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          const _ParchmentHairline(),
          const SizedBox(height: 8),
        ],
        if (rightItems.isEmpty)
          Expanded(
            flex: compact ? 0 : 1,
            child: const Center(
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: 28),
                child: Text(
                  '本册已阅毕',
                  style: TextStyle(
                    fontSize: 12,
                    color: SproutGameColors.inkMuted,
                  ),
                ),
              ),
            ),
          )
        else if (compact)
          _buildAlmanac2x2Grid(rightItems, compact: true)
        else
          Expanded(child: _buildAlmanac2x2Grid(rightItems, compact: false)),
        const SizedBox(height: 8),
        Row(
          children: [
            if (compact)
              SproutGameButton(
                label: '‹ 上一页',
                tone: SproutGameButtonTone.parchment,
                compact: true,
                onTap: page > 0 ? () => _turnAlmanacPage(page - 1) : null,
              ),
            if (!compact)
              Text(
                'P.${page * 2 + 2}',
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: SproutGameColors.inkMuted,
                  fontFeatures: kTabularFigures,
                ),
              )
            else
              Expanded(
                child: Text(
                  '${page + 1} / $totalPages',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: SproutGameColors.inkSecondary,
                  ),
                ),
              ),
            if (!compact) const Spacer(),
            SproutGameButton(
              label: '下一页 ›',
              tone: SproutGameButtonTone.parchment,
              compact: true,
              onTap: page + 1 < totalPages
                  ? () => _turnAlmanacPage(page + 1)
                  : null,
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildAlmanac2x2Grid(
    List<SproutVarietyProgress> items, {
    required bool compact,
  }) {
    final row1 = items.take(2).toList();
    final row2 = items.skip(2).take(2).toList();

    Widget buildRow(List<SproutVarietyProgress> rowItems) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < 2; i++) ...[
            if (i > 0)
              Container(
                width: 1,
                margin: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                color: SproutGameColors.woodFrame.withValues(alpha: 0.16),
              ),
            Expanded(
              child: i < rowItems.length
                  ? _AlmanacInkedSpecimenCell(
                      item: rowItems[i],
                      onTap: () => showSproutSpecimenDetail(
                        context,
                        garden: widget.garden,
                        item: rowItems[i],
                        skyPhase: widget.activeSkyPhase,
                        onInspectDay: (spec) => widget.onInspectDay(
                          spec,
                          widget.garden.profile.equippedPot,
                        ),
                        onAddToShelf: (spec, v) => widget.onAddToShelf(
                          spec,
                          preferredVariety: v,
                        ),
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          ],
        ],
      );
    }

    if (compact) {
      return Column(
        children: [
          SizedBox(height: 176, child: buildRow(row1)),
          if (row2.isNotEmpty) ...[
            const _ParchmentHairline(verticalPad: 6),
            SizedBox(height: 176, child: buildRow(row2)),
          ],
        ],
      );
    }

    return Column(
      children: [
        Expanded(child: buildRow(row1)),
        const _ParchmentHairline(verticalPad: 4),
        Expanded(
          child: row2.isNotEmpty ? buildRow(row2) : const SizedBox.shrink(),
        ),
      ],
    );
  }

  // ═══════════════════════════════════════════════════════════════════════
  // 第 4 章：沉浸式花器与徽章装扮（左页实景拱窗 + 右页大尺寸 6 格分页）
  // ═══════════════════════════════════════════════════════════════════════

  Widget _buildDressingLeftPage(bool compact) {
    final g = widget.garden;
    final live = widget.live;
    final pot = g.profile.equippedPot;
    final badge = g.profile.featuredBadge;
    final backdrop = _backdropFor(widget.activeSkyPhase);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _PageHeader(
          prop: SproutPropKind.potRack,
          title: '器物实时试穿窗',
        ),
        const SizedBox(height: 12),
        // 沉浸式实景花房拱窗试穿台（实景手绘温室天光背景 + 木窗台 + 196px 大盆栽）
        Center(
          child: Container(
            width: compact ? 224 : 264,
            height: compact ? 228 : 272,
            decoration: BoxDecoration(
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(132),
                bottom: Radius.circular(18),
              ),
              border: Border.all(
                color: const Color(0xFF6B482B),
                width: 3.0,
              ),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x3024150A),
                  blurRadius: 12,
                  offset: Offset(0, 4),
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(129),
                bottom: Radius.circular(15),
              ),
              child: Stack(
                alignment: Alignment.bottomCenter,
                children: [
                  Positioned.fill(
                    child: Image.asset(
                      backdrop.assetPath,
                      fit: BoxFit.cover,
                      alignment: Alignment.center,
                      filterQuality: FilterQuality.low,
                      errorBuilder: (_, __, ___) => const ColoredBox(
                        color: Color(0xFFE7DBC6),
                      ),
                    ),
                  ),
                  // 底部木质实景窗台承托
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    height: 36,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Color(0xFF9C724A), Color(0xFF6D4B2E)],
                        ),
                        border: Border(
                          top: BorderSide(
                            color: const Color(0xFFF6DFAB).withValues(alpha: 0.65),
                            width: 1.5,
                          ),
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    bottom: 14,
                    child: QingyaPottedSprout(
                      stage: live.stage,
                      variety: live.variety,
                      pot: pot,
                      mood: live.mood,
                      size: compact ? 168 : 204,
                      animate: false,
                    ),
                  ),
                  if (badge != null)
                    Positioned(
                      top: 24,
                      right: 22,
                      child: Container(
                        padding: const EdgeInsets.all(5),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: SproutGameColors.parchmentElevated
                              .withValues(alpha: 0.94),
                          border: Border.all(
                            color: SproutGameColors.brassGold,
                            width: 1.6,
                          ),
                          boxShadow: const [
                            BoxShadow(
                              color: Color(0x401E1108),
                              blurRadius: 6,
                              offset: Offset(0, 2),
                            ),
                          ],
                        ),
                        child: QingyaMilestoneBadgeArt(
                          badge: badge,
                          size: 38,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 12),
        Center(
          child: Text(
            '${pot.labelZh}${badge != null ? ' · ${badge.labelZh}' : ''}',
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w800,
              color: SproutGameColors.inkPrimary,
            ),
          ),
        ),
        const SizedBox(height: 12),
        const _ParchmentHairline(),
        const SizedBox(height: 10),
        Center(
          child: Wrap(
            spacing: 6,
            runSpacing: 6,
            alignment: WrapAlignment.center,
            children: [
              for (final item in const <(GreenhouseSkyPhase?, String)>[
                (null, '实时'),
                (GreenhouseSkyPhase.morning, '晨光'),
                (GreenhouseSkyPhase.day, '晴昼'),
                (GreenhouseSkyPhase.dusk, '暮霞'),
                (GreenhouseSkyPhase.night, '静夜'),
              ])
                SproutGameRibbonChip(
                  label: item.$2,
                  selected: widget.skyPhaseOverride == item.$1,
                  onTap: () => widget.onSkyPhaseChanged(item.$1),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildDressingRightPage(_BookSpreadState spread, bool compact) {
    final g = widget.garden;
    final filteredPots = [
      for (final p in g.pots)
        if (spread.dressingTheme == null || p.pot.theme == spread.dressingTheme)
          p,
    ];
    final filteredBadges = [
      for (final b in g.badges)
        if (spread.dressingTheme == null ||
            b.badge.theme == spread.dressingTheme)
          b,
    ];
    const perPage = 6;
    final totalItems = spread.dressingShowBadges
        ? filteredBadges.length
        : filteredPots.length;
    final totalPages = math.max(1, (totalItems / perPage).ceil());
    final page = spread.dressingPage.clamp(0, totalPages - 1);
    final start = page * perPage;

    final pagePots = filteredPots.skip(start).take(perPage).toList();
    final pageBadges = filteredBadges.skip(start).take(perPage).toList();

    Widget buildTile(int idx) {
      if (!spread.dressingShowBadges) {
        if (idx >= pagePots.length) return const SizedBox.shrink();
        final item = pagePots[idx];
        return InkWell(
          onTap: item.unlocked ? () => widget.onEquipPot(item.pot) : null,
          borderRadius: BorderRadius.circular(11),
          child: Container(
            padding: const EdgeInsets.fromLTRB(6, 6, 6, 5),
            decoration: BoxDecoration(
              color: item.equipped
                  ? const Color(0x22477857)
                  : const Color(0x0A6B5342),
              borderRadius: BorderRadius.circular(11),
              border: Border.all(
                color: item.equipped
                    ? SproutGameColors.botanicalGreen
                    : SproutGameColors.woodFrame.withValues(alpha: 0.20),
                width: item.equipped ? 1.5 : 0.85,
              ),
            ),
            child: Column(
              children: [
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, box) {
                      final sz = math
                          .min(box.maxWidth * 0.88, box.maxHeight * 0.94)
                          .clamp(68.0, 108.0);
                      return Center(
                        child: QingyaPotArt(
                          pot: item.pot,
                          size: sz,
                          locked: !item.unlocked,
                        ),
                      );
                    },
                  ),
                ),
                Text(
                  item.pot.labelZh,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w800,
                    color: SproutGameColors.inkPrimary,
                  ),
                ),
                Text(
                  item.equipped
                      ? '已装备'
                      : (item.unlocked
                          ? '可换盆'
                          : '${item.progress}/${item.effectiveTarget}'),
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: item.equipped
                        ? SproutGameColors.botanicalGreen
                        : SproutGameColors.inkMuted,
                  ),
                ),
              ],
            ),
          ),
        );
      } else {
        if (idx >= pageBadges.length) return const SizedBox.shrink();
        final item = pageBadges[idx];
        return InkWell(
          onTap: item.unlocked
              ? () => widget.onFeatureBadge(item.featured ? null : item.badge)
              : null,
          borderRadius: BorderRadius.circular(11),
          child: Container(
            padding: const EdgeInsets.fromLTRB(6, 6, 6, 5),
            decoration: BoxDecoration(
              color: item.featured
                  ? const Color(0x24C47A24)
                  : const Color(0x0A6B5342),
              borderRadius: BorderRadius.circular(11),
              border: Border.all(
                color: item.featured
                    ? SproutGameColors.botanicalAmber
                    : SproutGameColors.woodFrame.withValues(alpha: 0.20),
                width: item.featured ? 1.5 : 0.85,
              ),
            ),
            child: Column(
              children: [
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, box) {
                      final sz = math
                          .min(box.maxWidth * 0.86, box.maxHeight * 0.92)
                          .clamp(64.0, 102.0);
                      return Center(
                        child: QingyaMilestoneBadgeArt(
                          badge: item.badge,
                          size: sz,
                          unlocked: item.unlocked,
                        ),
                      );
                    },
                  ),
                ),
                Text(
                  item.badge.labelZh,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w800,
                    color: SproutGameColors.inkPrimary,
                  ),
                ),
                Text(
                  item.featured
                      ? '佩戴中'
                      : (item.unlocked
                          ? '可佩戴'
                          : '${item.progress}/${item.target}'),
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: item.featured
                        ? SproutGameColors.botanicalAmber
                        : SproutGameColors.inkMuted,
                  ),
                ),
              ],
            ),
          ),
        );
      }
    }

    Widget buildGrid() {
      return Column(
        children: [
          Expanded(
            flex: compact ? 0 : 1,
            child: SizedBox(
              height: compact ? 156 : null,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < 3; i++) ...[
                    if (i > 0) const SizedBox(width: 8),
                    Expanded(child: buildTile(i)),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            flex: compact ? 0 : 1,
            child: SizedBox(
              height: compact ? 156 : null,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 3; i < 6; i++) ...[
                    if (i > 3) const SizedBox(width: 8),
                    Expanded(child: buildTile(i)),
                  ],
                ],
              ),
            ),
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: SproutGameButton(
                label:
                    '花器 (${g.pots.where((p) => p.unlocked).length}/${g.pots.length})',
                tone: !spread.dressingShowBadges
                    ? SproutGameButtonTone.wood
                    : SproutGameButtonTone.parchment,
                compact: true,
                expand: true,
                onTap: () => _switchDressingTab(false),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: SproutGameButton(
                label: '荣誉徽章 (${g.unlockedBadgeCount}/${g.badges.length})',
                tone: spread.dressingShowBadges
                    ? SproutGameButtonTone.wood
                    : SproutGameButtonTone.parchment,
                compact: true,
                expand: true,
                onTap: () => _switchDressingTab(true),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            SproutGameRibbonChip(
              label: '全部主题',
              selected: spread.dressingTheme == null,
              onTap: () => _commitSpread(
                _spread.copyWith(clearDressingTheme: true, dressingPage: 0),
              ),
            ),
            SproutGameRibbonChip(
              label: '中国传统器物',
              selected: spread.dressingTheme == SproutTheme.cnTraditional,
              accent: const Color(0xFFB5493E),
              onTap: () => _commitSpread(
                _spread.copyWith(
                  dressingTheme: SproutTheme.cnTraditional,
                  dressingPage: 0,
                ),
              ),
            ),
            SproutGameRibbonChip(
              label: '轻芽经典',
              selected: spread.dressingTheme == SproutTheme.classic,
              onTap: () => _commitSpread(
                _spread.copyWith(
                  dressingTheme: SproutTheme.classic,
                  dressingPage: 0,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        if (compact) buildGrid() else Expanded(child: buildGrid()),
        const SizedBox(height: 8),
        Row(
          children: [
            SproutGameButton(
              label: '‹ 上一页',
              tone: SproutGameButtonTone.parchment,
              compact: true,
              onTap: page > 0 ? () => _turnDressingPage(page - 1) : null,
            ),
            Expanded(
              child: Text(
                '${page + 1} / $totalPages',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: SproutGameColors.inkSecondary,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ),
            SproutGameButton(
              label: '下一页 ›',
              tone: SproutGameButtonTone.parchment,
              compact: true,
              onTap: page + 1 < totalPages
                  ? () => _turnDressingPage(page + 1)
                  : null,
            ),
          ],
        ),
      ],
    );
  }

  // ═══════════════════════════════════════════════════════════════════════
  // 第 5 章：花期手账日历（Calendar）
  // ═══════════════════════════════════════════════════════════════════════

  Widget _buildCalendarLeftPage(_BookSpreadState spread, bool compact) {
    final g = widget.garden;
    final month = spread.activeMonth;
    final monthIdx = widget.months.indexWhere(
      (m) => m.year == month.year && m.month == month.month,
    );
    final byDay = {for (final d in g.days) d.day: d};
    final daysInMonth = DateTime(month.year, month.month + 1, 0).day;
    final firstWeekday = DateTime(month.year, month.month, 1).weekday;
    final leadingBlanks = firstWeekday - 1;
    final totalCells = leadingBlanks + daysInMonth;

    final grid = GridView.builder(
      shrinkWrap: compact,
      physics: compact ? const NeverScrollableScrollPhysics() : null,
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 7,
        mainAxisSpacing: 5,
        crossAxisSpacing: 5,
        childAspectRatio: 0.90,
      ),
      itemCount: totalCells,
      itemBuilder: (context, idx) {
        if (idx < leadingBlanks) return const SizedBox.shrink();
        final dayNum = idx - leadingBlanks + 1;
        final key =
            '${month.year.toString().padLeft(4, '0')}-${month.month.toString().padLeft(2, '0')}-${dayNum.toString().padLeft(2, '0')}';
        final sp = byDay[key];
        final isSelected = (spread.selectedCalendarDay ?? g.today) == key;
        final isToday = key == g.today;
        final dim = switch (spread.calendarFilter) {
          _CalendarFilter.all => false,
          _CalendarFilter.blooms => sp == null || !sp.isBloom,
          _CalendarFilter.noted => sp == null || sp.note.trim().isEmpty,
        };

        return Opacity(
          opacity: dim ? 0.30 : 1.0,
          child: InkWell(
            onTap: () {
              qingyaHapticSelection();
              _syncNoteControllerForDay(key);
              _commitSpread(
                _spread.copyWith(
                  selectedCalendarDay: key,
                  selectedDrawIndex: 0,
                ),
              );
            },
            borderRadius: BorderRadius.circular(8),
            child: Container(
              padding: const EdgeInsets.all(2),
              decoration: BoxDecoration(
                color: isSelected
                    ? const Color(0x28477857)
                    : (sp != null && sp.isBloom
                        ? const Color(0x14C47A24)
                        : const Color(0x0A6B5342)),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: isSelected
                      ? SproutGameColors.botanicalGreen
                      : (isToday
                          ? SproutGameColors.botanicalAmber.withValues(alpha: 0.7)
                          : SproutGameColors.woodFrame.withValues(alpha: 0.20)),
                  width: isSelected ? 1.5 : 0.85,
                ),
              ),
              child: Stack(
                children: [
                  Positioned(
                    top: 1,
                    left: 3,
                    child: Text(
                      '$dayNum${isToday ? '今' : ''}',
                      style: TextStyle(
                        fontSize: 9.5,
                        fontWeight: isSelected || isToday
                            ? FontWeight.w800
                            : FontWeight.w600,
                        color: isSelected
                            ? SproutGameColors.botanicalGreen
                            : SproutGameColors.inkSecondary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ),
                  if (sp != null && sp.isBloom && sp.variety != null)
                    Center(
                      child: Padding(
                        padding: const EdgeInsets.only(top: 7),
                        child: QingyaPlantArt(
                          stage: SproutStage.bloom,
                          variety: sp.variety,
                          size: compact ? 22 : 32,
                        ),
                      ),
                    ),
                  if (sp != null && sp.effectiveDrawCount > 1)
                    Positioned(
                      right: 2,
                      bottom: 1,
                      child: Text(
                        '×${sp.effectiveDrawCount}',
                        style: const TextStyle(
                          fontSize: 8.5,
                          fontWeight: FontWeight.w800,
                          color: SproutGameColors.botanicalAmber,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                    ),
                  if (sp != null && sp.note.trim().isNotEmpty)
                    Positioned(
                      right: 3,
                      top: 3,
                      child: Container(
                        width: 4.5,
                        height: 4.5,
                        decoration: const BoxDecoration(
                          shape: BoxShape.circle,
                          color: SproutGameColors.waxSealRed,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );

    final monthSwitcher = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SproutGameButton(
          label: '‹',
          tone: SproutGameButtonTone.parchment,
          compact: true,
          onTap: monthIdx > 0
              ? () => widget.onSelectMonth(widget.months[monthIdx - 1])
              : null,
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Text(
            '${month.year}.${month.month.toString().padLeft(2, '0')}',
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w800,
              color: SproutGameColors.inkPrimary,
              fontFeatures: kTabularFigures,
            ),
          ),
        ),
        SproutGameButton(
          label: '›',
          tone: SproutGameButtonTone.parchment,
          compact: true,
          onTap: monthIdx >= 0 && monthIdx + 1 < widget.months.length
              ? () => widget.onSelectMonth(widget.months[monthIdx + 1])
              : null,
        ),
      ],
    );

    final topSection = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (compact) ...[
          const _PageHeader(
            prop: SproutPropKind.calendarBoard,
            title: '花圃手账日历',
          ),
          const SizedBox(height: 6),
          monthSwitcher,
        ] else
          Row(
            children: [
              const Expanded(
                child: _PageHeader(
                  prop: SproutPropKind.calendarBoard,
                  title: '花圃手账日历',
                ),
              ),
              monthSwitcher,
            ],
          ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            SproutGameRibbonChip(
              label: '全部',
              selected: spread.calendarFilter == _CalendarFilter.all,
              onTap: () => _commitSpread(
                _spread.copyWith(calendarFilter: _CalendarFilter.all),
              ),
            ),
            SproutGameRibbonChip(
              label: '开花',
              selected: spread.calendarFilter == _CalendarFilter.blooms,
              onTap: () => _commitSpread(
                _spread.copyWith(calendarFilter: _CalendarFilter.blooms),
              ),
            ),
            SproutGameRibbonChip(
              label: '有手记',
              selected: spread.calendarFilter == _CalendarFilter.noted,
              accent: SproutGameColors.waxSealRed,
              onTap: () => _commitSpread(
                _spread.copyWith(calendarFilter: _CalendarFilter.noted),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            for (final w in const ['一', '二', '三', '四', '五', '六', '日'])
              Expanded(
                child: Text(
                  w,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: SproutGameColors.inkMuted,
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 5),
      ],
    );

    if (compact) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [topSection, grid],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [topSection, Expanded(child: grid)],
    );
  }

  Widget _buildCalendarRightPage(
    _BookSpreadState spread,
    bool compact, {
    bool isSnapshot = false,
  }) {
    final g = widget.garden;
    final spec = _specimenByDay(spread.selectedCalendarDay);
    if (spec == null) {
      return const Center(
        child: Text(
          '点选左侧日期查看',
          style: TextStyle(fontSize: 12.5, color: SproutGameColors.inkMuted),
        ),
      );
    }
    final draws = spec.draws;
    final safeIdx =
        draws.isEmpty ? 0 : spread.selectedDrawIndex.clamp(0, draws.length - 1);
    final activeVariety =
        draws.isNotEmpty ? draws[safeIdx].variety : spec.variety;
    final isToday = spec.day == g.today;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text(
              '${spec.day}${isToday ? ' · 今日' : ''}',
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w800,
                color: SproutGameColors.inkPrimary,
                fontFeatures: kTabularFigures,
              ),
            ),
            const Spacer(),
            if (spec.isHarvested)
              const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  QingyaPropArt(prop: SproutPropKind.harvestSeal, size: 15),
                  SizedBox(width: 3),
                  Text(
                    '已收录',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: SproutGameColors.botanicalGreen,
                    ),
                  ),
                ],
              ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Container(
              width: 108,
              height: 108,
              decoration: BoxDecoration(
                color: const Color(0x146B5342),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: SproutGameColors.woodFrame.withValues(alpha: 0.24),
                ),
              ),
              alignment: Alignment.center,
              child: QingyaPottedSprout(
                stage: activeVariety != null ? SproutStage.bloom : spec.stage,
                variety: activeVariety,
                pot: g.profile.equippedPot,
                size: 100,
                animate: false,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    activeVariety?.labelZh ?? spec.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w800,
                      color: SproutGameColors.inkPrimary,
                    ),
                  ),
                  if (activeVariety != null) ...[
                    const SizedBox(height: 5),
                    SproutRarityBadge(rarity: activeVariety.rarity),
                  ],
                ],
              ),
            ),
          ],
        ),
        if (draws.length > 1) ...[
          const SizedBox(height: 10),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (var i = 0; i < draws.length; i++) ...[
                  if (i > 0) const SizedBox(width: 6),
                  SproutGameRibbonChip(
                    label: '#${draws[i].slot} ${draws[i].variety.labelZh}',
                    selected: i == safeIdx,
                    onTap: () => _commitSpread(
                      _spread.copyWith(selectedDrawIndex: i),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
        const SizedBox(height: 10),
        const _ParchmentHairline(),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: _MiniInkMetric(label: '成长分', value: '${spec.score}'),
            ),
            Expanded(
              child: _MiniInkMetric(label: '调用', value: '${spec.eventCount}'),
            ),
            Expanded(
              child: _MiniInkMetric(
                label: '缓存',
                value: spec.cacheHitRate != null
                    ? '${(spec.cacheHitRate! * 100).round()}%'
                    : '--',
              ),
            ),
            Expanded(
              child: _MiniInkMetric(
                label: '收获',
                value: '${spec.effectiveDrawCount}',
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        const _ParchmentHairline(),
        const SizedBox(height: 8),
        if (isSnapshot)
          Container(
            height: 78,
            padding: const EdgeInsets.all(10),
            alignment: Alignment.topLeft,
            decoration: BoxDecoration(
              color: const Color(0x146B5342),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: SproutGameColors.woodFrame.withValues(alpha: 0.30),
              ),
            ),
            child: Text(
              spec.note.trim().isEmpty ? '写一句今日温室手记…' : spec.note,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                color: spec.note.trim().isEmpty
                    ? SproutGameColors.inkMuted
                    : SproutGameColors.inkPrimary,
              ),
            ),
          )
        else
          TextField(
            controller: _noteCtrl,
            maxLines: 3,
            maxLength: 140,
            style: const TextStyle(
              fontSize: 12.5,
              color: SproutGameColors.inkPrimary,
            ),
            decoration: InputDecoration(
              hintText: '写一句今日温室手记…',
              hintStyle: const TextStyle(
                fontSize: 12,
                color: SproutGameColors.inkMuted,
              ),
              filled: true,
              fillColor: const Color(0x146B5342),
              contentPadding: const EdgeInsets.all(10),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: BorderSide(
                  color: SproutGameColors.woodFrame.withValues(alpha: 0.30),
                ),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: BorderSide(
                  color: SproutGameColors.woodFrame.withValues(alpha: 0.30),
                ),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(
                  color: SproutGameColors.botanicalGreen,
                  width: 1.4,
                ),
              ),
            ),
          ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if (spec.isBloom)
              SproutGameButton(
                label: '摆上花架',
                icon: Icons.shelves,
                tone: SproutGameButtonTone.parchment,
                compact: true,
                onTap: () => widget.onAddToShelf(
                  spec,
                  preferredVariety: activeVariety,
                ),
              ),
            if (spec.isBloom)
              SproutGameButton(
                label: spec.isPinned ? '已置顶' : '置顶',
                icon: Icons.push_pin_outlined,
                tone: spec.isPinned
                    ? SproutGameButtonTone.sage
                    : SproutGameButtonTone.parchment,
                compact: true,
                onTap: () => widget.onTogglePin(spec.day, !spec.isPinned),
              ),
            SproutGameButton(
              label: _savingNote ? '保存中…' : '保存手记',
              icon: Icons.check_rounded,
              tone: SproutGameButtonTone.wood,
              compact: true,
              loading: _savingNote,
              onTap: _savingNote
                  ? null
                  : () async {
                      setState(() => _savingNote = true);
                      try {
                        await widget.onSaveNote(spec.day, _noteCtrl.text);
                      } finally {
                        if (mounted) setState(() => _savingNote = false);
                      }
                    },
            ),
          ],
        ),
      ],
    );
  }
}

/// 真实双面内容 3D 羊皮纸翻页舞台：
/// - 静态底层先展示未翻一侧旧页与被揭开一侧新页；
/// - 绕中轴书脊掀起的一整张实体纸叶自带与书本像素对齐的原画羊皮纸肌理、四角花纹与真实图文内容；
/// - 前半程旧页迎向读者自然抬升（正透视微放大，真实光照渐暗），后半程新页自中轴舒展落下并渐亮贴合，
///   全程配扫掠投影、书脊折痕与纸边厚度高光，60 FPS 丝滑无跳变。
class _Book3DPageFlipStage extends StatelessWidget {
  const _Book3DPageFlipStage({
    required this.animation,
    required this.forward,
    required this.bookW,
    required this.bookH,
    required this.pagePad,
    required this.spineGap,
    required this.fromLeft,
    required this.fromRight,
    required this.toLeft,
    required this.toRight,
  });

  final Animation<double> animation;
  final bool forward;
  final double bookW;
  final double bookH;
  final EdgeInsets pagePad;
  final double spineGap;
  final Widget fromLeft;
  final Widget fromRight;
  final Widget toLeft;
  final Widget toRight;

  static const Curve _kFlipCurve = Cubic(0.38, 0.04, 0.22, 1.0);

  @override
  Widget build(BuildContext context) {
    // 严格裁切至 ui_journal_spread.png 纯米白内页纸面区域（彻底剔除深棕底缘叠页与外封皮革！）
    final insetX = (bookW * 0.068).clamp(32.0, 76.0);
    final insetTop = (bookH * 0.060).clamp(24.0, 46.0);
    final insetBottom = (bookH * 0.148).clamp(58.0, 108.0);
    final leafW = bookW * 0.5 - insetX;
    final leafH = bookH - insetTop - insetBottom;

    final leftLeafPad = EdgeInsets.fromLTRB(
      math.max(0.0, pagePad.left - insetX),
      math.max(0.0, pagePad.top - insetTop),
      spineGap * 0.5,
      math.max(0.0, pagePad.bottom - insetBottom),
    );
    final rightLeafPad = EdgeInsets.fromLTRB(
      spineGap * 0.5,
      math.max(0.0, pagePad.top - insetTop),
      math.max(0.0, pagePad.right - insetX),
      math.max(0.0, pagePad.bottom - insetBottom),
    );

    final baseLeft = forward ? fromLeft : toLeft;
    final baseRight = forward ? toRight : fromRight;

    return IgnorePointer(
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // 第 1 层：静态底层跨页（正向时左=旧左、右=新右；反向时左=新左、右=旧右）
          Positioned.fill(
            child: Padding(
              padding: pagePad,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: baseLeft),
                  SizedBox(width: spineGap),
                  Expanded(child: baseRight),
                ],
              ),
            ),
          ),

          // 第 2 & 3 层：扫掠底影 + 绕中央书脊真实翻转的双面纸叶
          AnimatedBuilder(
            animation: animation,
            builder: (context, _) {
              final t = _kFlipCurve.transform(animation.value.clamp(0.0, 1.0));
              final firstHalf = t < 0.5;
              final halfT = firstHalf ? (t * 2.0) : ((t - 0.5) * 2.0);

              final bool onLeftSide;
              final Widget leafContent;
              final double angle;
              final double shadeAlpha;
              final double sheenCenter;

              if (forward) {
                if (firstHalf) {
                  // 右页绕书脊迎面掀起（0 -> +π/2）
                  onLeftSide = false;
                  leafContent = fromRight;
                  angle = halfT * (math.pi / 2);
                  shadeAlpha = 0.24 * Curves.easeIn.transform(halfT);
                  sheenCenter = 0.92 - halfT * 0.72;
                } else {
                  // 新左页自中轴舒展落下（-π/2 -> 0）
                  onLeftSide = true;
                  leafContent = toLeft;
                  angle = -(1.0 - halfT) * (math.pi / 2);
                  shadeAlpha = 0.22 * Curves.easeOut.transform(1.0 - halfT);
                  sheenCenter = 0.20 + halfT * 0.72;
                }
              } else {
                if (firstHalf) {
                  // 左页绕书脊迎面掀起（0 -> -π/2）
                  onLeftSide = true;
                  leafContent = fromLeft;
                  angle = -halfT * (math.pi / 2);
                  shadeAlpha = 0.24 * Curves.easeIn.transform(halfT);
                  sheenCenter = 0.08 + halfT * 0.72;
                } else {
                  // 新右页自中轴舒展落下（+π/2 -> 0）
                  onLeftSide = false;
                  leafContent = toRight;
                  angle = (1.0 - halfT) * (math.pi / 2);
                  shadeAlpha = 0.22 * Curves.easeOut.transform(1.0 - halfT);
                  sheenCenter = 0.80 - halfT * 0.72;
                }
              }

              final liftSin = math.sin(angle.abs()).clamp(0.0, 1.0);
              final castReach = firstHalf
                  ? (1.0 - halfT * 0.78).clamp(0.18, 1.0)
                  : (0.20 + halfT * 0.80).clamp(0.20, 1.0);
              final castAlpha = firstHalf
                  ? 0.34 * (1.0 - halfT * 0.52) * math.sin(
                      (0.15 + halfT * 0.85) * math.pi,
                    ).clamp(0.25, 1.0)
                  : 0.32 * (1.0 - halfT);

              return Stack(
                clipBehavior: Clip.none,
                children: [
                  // 被揭开 / 将被覆合页上的扫掠柔和阴影
                  Positioned(
                    left: onLeftSide ? insetX : bookW * 0.5,
                    top: insetTop,
                    width: leafW,
                    height: leafH,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: onLeftSide
                              ? Alignment.centerRight
                              : Alignment.centerLeft,
                          end: onLeftSide
                              ? Alignment.centerLeft
                              : Alignment.centerRight,
                          stops: [
                            0.0,
                            (castReach * 0.55).clamp(0.05, 0.90),
                            castReach.clamp(0.10, 1.0),
                          ],
                          colors: [
                            Color.fromRGBO(38, 22, 10, castAlpha),
                            Color.fromRGBO(48, 28, 14, castAlpha * 0.42),
                            Colors.transparent,
                          ],
                        ),
                      ),
                    ),
                  ),

                  // 绕中轴书脊 3D 翻动的实体纸叶（带原画羊皮纸肌理、四角花纹与真实双面图文）
                  Positioned(
                    left: onLeftSide ? insetX : bookW * 0.5,
                    top: insetTop,
                    width: leafW,
                    height: leafH,
                    child: Transform(
                      alignment: onLeftSide
                          ? Alignment.centerRight
                          : Alignment.centerLeft,
                      transform: Matrix4.identity()
                        ..setEntry(3, 2, 0.00048)
                        ..rotateY(angle),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.horizontal(
                            left: onLeftSide
                                ? const Radius.circular(6)
                                : Radius.zero,
                            right: onLeftSide
                                ? Radius.zero
                                : const Radius.circular(6),
                          ),
                          border: Border(
                            top: BorderSide(
                              color: Color.fromRGBO(166, 134, 96, 0.45 * liftSin),
                              width: 0.9,
                            ),
                            bottom: BorderSide(
                              color: Color.fromRGBO(152, 118, 82, 0.50 * liftSin),
                              width: 0.9,
                            ),
                            left: onLeftSide
                                ? BorderSide(
                                    color: Color.fromRGBO(
                                      152,
                                      118,
                                      82,
                                      0.55 * liftSin,
                                    ),
                                    width: 1.0,
                                  )
                                : BorderSide.none,
                            right: onLeftSide
                                ? BorderSide.none
                                : BorderSide(
                                    color: Color.fromRGBO(
                                      152,
                                      118,
                                      82,
                                      0.55 * liftSin,
                                    ),
                                    width: 1.0,
                                  ),
                          ),
                          boxShadow: [
                            if (liftSin > 0.02)
                              BoxShadow(
                                color: Color.fromRGBO(
                                  30,
                                  16,
                                  7,
                                  0.28 * liftSin,
                                ),
                                blurRadius: 18 * liftSin + 4,
                                spreadRadius: 0.5 * liftSin,
                                offset: Offset(
                                  (onLeftSide ? -8 : 8) * liftSin,
                                  5 * liftSin,
                                ),
                              ),
                          ],
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.horizontal(
                            left: onLeftSide
                                ? const Radius.circular(6)
                                : Radius.zero,
                            right: onLeftSide
                                ? Radius.zero
                                : const Radius.circular(6),
                          ),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              // 原画书页纸基（与底层 ui_journal_spread.png 像素完全咬合）
                              const ColoredBox(
                                color: SproutGameColors.parchment,
                              ),
                              Positioned(
                                left: onLeftSide ? -insetX : -bookW * 0.5,
                                top: -insetTop,
                                width: bookW,
                                height: bookH,
                                child: Image.asset(
                                  SproutGameUiSkin.journalSpread.assetPath,
                                  fit: BoxFit.fill,
                                  filterQuality: FilterQuality.medium,
                                  errorBuilder: (_, __, ___) =>
                                      const SizedBox.shrink(),
                                ),
                              ),

                              // 纸叶上承载的真实图文内容（版心坐标与静止双页 100% 重合）
                              Padding(
                                padding:
                                    onLeftSide ? leftLeafPad : rightLeafPad,
                                child: leafContent,
                              ),

                              // 纸面曲率高光与真实光照方向压暗
                              Positioned.fill(
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    gradient: LinearGradient(
                                      begin: Alignment.centerLeft,
                                      end: Alignment.centerRight,
                                      stops: [
                                        0.0,
                                        (sheenCenter - 0.16).clamp(0.02, 0.90),
                                        sheenCenter.clamp(0.05, 0.95),
                                        (sheenCenter + 0.16).clamp(0.10, 0.98),
                                        1.0,
                                      ],
                                      colors: [
                                        Color.fromRGBO(
                                          44,
                                          27,
                                          14,
                                          shadeAlpha +
                                              (onLeftSide ? 0.0 : 0.14 * liftSin),
                                        ),
                                        Color.fromRGBO(
                                          44,
                                          27,
                                          14,
                                          shadeAlpha * 0.72,
                                        ),
                                        Color.fromRGBO(
                                          255,
                                          248,
                                          232,
                                          0.24 * liftSin,
                                        ),
                                        Color.fromRGBO(
                                          44,
                                          27,
                                          14,
                                          shadeAlpha * 0.72,
                                        ),
                                        Color.fromRGBO(
                                          44,
                                          27,
                                          14,
                                          shadeAlpha +
                                              (onLeftSide ? 0.14 * liftSin : 0.0),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),

                              // 书脊装订中缝折痕阴影
                              Align(
                                alignment: onLeftSide
                                    ? Alignment.centerRight
                                    : Alignment.centerLeft,
                                child: Container(
                                  width: 34,
                                  decoration: BoxDecoration(
                                    gradient: LinearGradient(
                                      begin: onLeftSide
                                          ? Alignment.centerRight
                                          : Alignment.centerLeft,
                                      end: onLeftSide
                                          ? Alignment.centerLeft
                                          : Alignment.centerRight,
                                      colors: [
                                        Color.fromRGBO(
                                          46,
                                          28,
                                          14,
                                          0.26 + 0.16 * liftSin,
                                        ),
                                        Color.fromRGBO(
                                          46,
                                          28,
                                          14,
                                          0.08 * liftSin,
                                        ),
                                        Colors.transparent,
                                      ],
                                    ),
                                  ),
                                ),
                              ),

                              // 纸叶外缘厚度反光与细描边
                              Align(
                                alignment: onLeftSide
                                    ? Alignment.centerLeft
                                    : Alignment.centerRight,
                                child: Container(
                                  width: 2.5,
                                  decoration: BoxDecoration(
                                    gradient: LinearGradient(
                                      begin: onLeftSide
                                          ? Alignment.centerLeft
                                          : Alignment.centerRight,
                                      end: onLeftSide
                                          ? Alignment.centerRight
                                          : Alignment.centerLeft,
                                      colors: [
                                        Color.fromRGBO(
                                          138,
                                          106,
                                          72,
                                          0.55 * liftSin,
                                        ),
                                        Color.fromRGBO(
                                          255,
                                          248,
                                          230,
                                          0.75 * liftSin,
                                        ),
                                      ],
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
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class _CompactJournalTab extends StatelessWidget {
  const _CompactJournalTab({
    required this.chapter,
    required this.selected,
    required this.badgeCount,
    required this.onTap,
  });

  final SproutBookChapter chapter;
  final bool selected;
  final int badgeCount;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: QingyaMotion.duration(
          context,
          const Duration(milliseconds: 140),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
        decoration: BoxDecoration(
          color: selected
              ? SproutGameColors.parchment
              : const Color(0x22FFF3DC),
          borderRadius: BorderRadius.circular(9),
          border: Border.all(
            color: selected
                ? SproutGameColors.brassHighlight
                : const Color(0x45D4A359),
            width: selected ? 1.3 : 0.8,
          ),
        ),
        child: Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.center,
          children: [
            Text(
              chapter.tabLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
                color: selected
                    ? SproutGameColors.inkPrimary
                    : const Color(0xFFECD8B8),
                height: 1.1,
              ),
            ),
            if (badgeCount > 0)
              Positioned(
                top: -9,
                right: -5,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4.5,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: SproutGameColors.waxSealRed,
                    borderRadius: BorderRadius.circular(99),
                    border: Border.all(
                      color: const Color(0xFFFFF4DC),
                      width: 0.9,
                    ),
                  ),
                  child: Text(
                    '+$badgeCount',
                    style: const TextStyle(
                      fontSize: 8.5,
                      fontWeight: FontWeight.w800,
                      color: Colors.white,
                      height: 1.05,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _BookmarkRibbonTab extends StatelessWidget {
  const _BookmarkRibbonTab({
    required this.chapter,
    required this.selected,
    required this.badgeCount,
    required this.onTap,
  });

  final SproutBookChapter chapter;
  final bool selected;
  final int badgeCount;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: QingyaMotion.duration(
            context,
            const Duration(milliseconds: 140),
          ),
          width: selected ? 62 : 52,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          decoration: BoxDecoration(
            color: selected
                ? chapter.ribbonColor
                : Color.lerp(
                    chapter.ribbonColor,
                    const Color(0xFF3A281D),
                    0.34,
                  ),
            borderRadius: const BorderRadius.horizontal(
              right: Radius.circular(10),
            ),
            border: Border.all(
              color: selected
                  ? const Color(0xFFF6DFAB)
                  : const Color(0x66F6DFAB),
              width: selected ? 1.5 : 1.0,
            ),
            boxShadow: const [
              BoxShadow(
                color: Color(0x451D1209),
                blurRadius: 6,
                offset: Offset(2, 2),
              ),
            ],
          ),
          child: Stack(
            clipBehavior: Clip.none,
            alignment: Alignment.center,
            children: [
              Text(
                chapter.tabLabel,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: selected ? FontWeight.w800 : FontWeight.w700,
                  color: const Color(0xFFFFF8EC),
                  height: 1.1,
                ),
              ),
              if (badgeCount > 0)
                Positioned(
                  top: -12,
                  right: -12,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: SproutGameColors.waxSealRed,
                      borderRadius: BorderRadius.circular(99),
                      border: Border.all(
                        color: const Color(0xFFFFF4DC),
                        width: 1,
                      ),
                    ),
                    child: Text(
                      '$badgeCount',
                      style: const TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w800,
                        color: Colors.white,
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

class _PageHeader extends StatelessWidget {
  const _PageHeader({
    required this.prop,
    required this.title,
    this.trailingText,
  });

  final SproutPropKind prop;
  final String title;
  final String? trailingText;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        QingyaPropArt(prop: prop, size: 24),
        const SizedBox(width: 7),
        Expanded(
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w800,
              color: SproutGameColors.inkPrimary,
              height: 1.15,
            ),
          ),
        ),
        if (trailingText != null)
          Text(
            trailingText!,
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w800,
              color: SproutGameColors.botanicalAmber,
              fontFeatures: kTabularFigures,
            ),
          ),
      ],
    );
  }
}

class _ParchmentHairline extends StatelessWidget {
  const _ParchmentHairline({this.verticalPad = 0});

  final double verticalPad;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.symmetric(vertical: verticalPad),
      child: Container(
        height: 1,
        color: SproutGameColors.woodFrame.withValues(alpha: 0.20),
      ),
    );
  }
}

class _InkedStatBlock extends StatelessWidget {
  const _InkedStatBlock({
    required this.label,
    required this.value,
    required this.sub,
    required this.accent,
  });

  final String label;
  final String value;
  final String sub;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: const TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: SproutGameColors.inkSecondary,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            value,
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w800,
              color: accent,
              fontFeatures: kTabularFigures,
              height: 1.1,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            sub,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 10.5,
              color: SproutGameColors.inkMuted,
            ),
          ),
        ],
      ),
    );
  }
}

class _DirectoryRow extends StatefulWidget {
  const _DirectoryRow({
    required this.prop,
    required this.title,
    required this.badge,
    required this.accent,
    required this.onTap,
  });

  final SproutPropKind prop;
  final String title;
  final String badge;
  final Color accent;
  final VoidCallback onTap;

  @override
  State<_DirectoryRow> createState() => _DirectoryRowState();
}

class _DirectoryRowState extends State<_DirectoryRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: QingyaMotion.duration(
            context,
            const Duration(milliseconds: 120),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
          decoration: BoxDecoration(
            color: _hovered ? const Color(0x188C6242) : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(
            children: [
              QingyaPropArt(prop: widget.prop, size: 30),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  widget.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w800,
                    color: SproutGameColors.inkPrimary,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: widget.accent.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(7),
                  border: Border.all(
                    color: widget.accent.withValues(alpha: 0.36),
                  ),
                ),
                child: Text(
                  widget.badge,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    color: widget.accent,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              const SizedBox(width: 4),
              const Icon(
                Icons.chevron_right_rounded,
                size: 18,
                color: SproutGameColors.inkMuted,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _QuestInkedRow extends StatelessWidget {
  const _QuestInkedRow({
    required this.quest,
    required this.claiming,
    this.onClaim,
    this.onGoNote,
  });

  final SproutDailyQuest quest;
  final bool claiming;
  final VoidCallback? onClaim;
  final VoidCallback? onGoNote;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Container(
          width: 36,
          height: 36,
          decoration: BoxDecoration(
            color: quest.claimed
                ? const Color(0x16477857)
                : const Color(0x1EC47A24),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: quest.claimed
                  ? SproutGameColors.botanicalGreen.withValues(alpha: 0.35)
                  : SproutGameColors.brassGold.withValues(alpha: 0.45),
            ),
          ),
          alignment: Alignment.center,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const QingyaPropArt(prop: SproutPropKind.wishTicket, size: 17),
              Text(
                '+${quest.rewardTickets}',
                style: const TextStyle(
                  fontSize: 9.5,
                  fontWeight: FontWeight.w800,
                  color: SproutGameColors.inkPrimary,
                  height: 1.0,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Flexible(
                    child: Text(
                      quest.titleZh,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w800,
                        color: SproutGameColors.inkPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '${quest.progress}/${quest.target}',
                    style: const TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: SproutGameColors.inkMuted,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 5),
              ClipRRect(
                borderRadius: BorderRadius.circular(99),
                child: LinearProgressIndicator(
                  value: quest.ratio,
                  minHeight: 5,
                  backgroundColor:
                      SproutGameColors.woodFrame.withValues(alpha: 0.14),
                  color: quest.claimed
                      ? SproutGameColors.botanicalGreen
                      : SproutGameColors.botanicalAmber,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        if (quest.claimed)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            decoration: BoxDecoration(
              color: const Color(0x16477857),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: SproutGameColors.botanicalGreen.withValues(alpha: 0.36),
              ),
            ),
            child: const Text(
              '已领取',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: SproutGameColors.botanicalGreen,
              ),
            ),
          )
        else if (quest.canClaim)
          SproutGameButton(
            label: claiming ? '领取中…' : '领取 +${quest.rewardTickets}',
            tone: SproutGameButtonTone.gold,
            compact: true,
            loading: claiming,
            onTap: claiming ? null : onClaim,
          )
        else if (onGoNote != null)
          SproutGameButton(
            label: '去写手记',
            tone: SproutGameButtonTone.parchment,
            compact: true,
            onTap: onGoNote,
          )
        else
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            decoration: BoxDecoration(
              color: const Color(0x0E6B5342),
              borderRadius: BorderRadius.circular(8),
            ),
            child: const Text(
              '进行中',
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: SproutGameColors.inkMuted,
              ),
            ),
          ),
      ],
    );
  }
}

class _GrowthMilestoneNode extends StatelessWidget {
  const _GrowthMilestoneNode({
    required this.slot,
    required this.threshold,
    required this.score,
    required this.drawn,
    this.variety,
  });

  final int slot;
  final int threshold;
  final int score;
  final bool drawn;
  final SproutVariety? variety;

  @override
  Widget build(BuildContext context) {
    final unlocked = score >= threshold || drawn;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
      decoration: BoxDecoration(
        color: drawn
            ? const Color(0x1A477857)
            : (unlocked ? const Color(0x1EC47A24) : const Color(0x0A6B5342)),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: drawn
              ? SproutGameColors.botanicalGreen.withValues(alpha: 0.45)
              : (unlocked
                  ? SproutGameColors.botanicalAmber.withValues(alpha: 0.45)
                  : SproutGameColors.woodFrame.withValues(alpha: 0.22)),
        ),
      ),
      child: Column(
        children: [
          if (variety != null)
            QingyaPlantArt(
              stage: SproutStage.bloom,
              variety: variety,
              size: 40,
            )
          else
            Icon(
              unlocked
                  ? Icons.auto_awesome_rounded
                  : Icons.lock_outline_rounded,
              size: 24,
              color: unlocked
                  ? SproutGameColors.botanicalAmber
                  : SproutGameColors.inkMuted,
            ),
          const SizedBox(height: 4),
          Text(
            variety?.labelZh ?? '$threshold 分',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: SproutGameColors.inkPrimary,
            ),
          ),
        ],
      ),
    );
  }
}

/// 书页原生墨印标本图版（无白框卡盒，大图 108px+ 呈现水彩花姿）。
class _AlmanacInkedSpecimenCell extends StatefulWidget {
  const _AlmanacInkedSpecimenCell({
    required this.item,
    required this.onTap,
  });

  final SproutVarietyProgress item;
  final VoidCallback onTap;

  @override
  State<_AlmanacInkedSpecimenCell> createState() =>
      _AlmanacInkedSpecimenCellState();
}

class _AlmanacInkedSpecimenCellState extends State<_AlmanacInkedSpecimenCell> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final v = item.variety;
    final rColor = SproutThemeTokens.rarityColor(context.qingya, v.rarity);

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: QingyaMotion.duration(
            context,
            const Duration(milliseconds: 130),
          ),
          padding: const EdgeInsets.fromLTRB(6, 5, 6, 5),
          decoration: BoxDecoration(
            color: _hovered ? const Color(0x168C6242) : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Column(
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1.5,
                    ),
                    decoration: BoxDecoration(
                      color: rColor.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      v.rarity.labelZh,
                      style: TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w800,
                        color: rColor,
                      ),
                    ),
                  ),
                  const Spacer(),
                  if (item.unlocked && item.count > 0)
                    Text(
                      '×${item.count}',
                      style: const TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: SproutGameColors.inkMuted,
                        fontFeatures: kTabularFigures,
                      ),
                    )
                  else
                    const Icon(
                      Icons.lock_outline_rounded,
                      size: 13,
                      color: SproutGameColors.inkMuted,
                    ),
                ],
              ),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, box) {
                    final artSize = math
                        .min(box.maxWidth * 0.90, box.maxHeight * 0.96)
                        .clamp(84.0, 148.0);
                    return Center(
                      child: QingyaPlantArt(
                        stage: SproutStage.bloom,
                        variety: v,
                        size: artSize,
                        silhouette: !item.unlocked,
                      ),
                    );
                  },
                ),
              ),
              Text(
                v.labelZh,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w800,
                  color: SproutGameColors.inkPrimary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MiniInkMetric extends StatelessWidget {
  const _MiniInkMetric({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Text(
          value,
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w800,
            color: SproutGameColors.inkPrimary,
            fontFeatures: kTabularFigures,
          ),
        ),
        Text(
          label,
          style: const TextStyle(
            fontSize: 10,
            color: SproutGameColors.inkMuted,
          ),
        ),
      ],
    );
  }
}
