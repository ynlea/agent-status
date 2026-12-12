import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/sprout_garden.dart';
import '../../../domain/sprout_growth.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../common/glass_surface.dart';
import '../common/sprout_art.dart';
import 'sprout_theme_tokens.dart';

enum _CalendarDayFilter { all, bloomOnly, withNote }

/// 花圃日历与标本手记页签：
/// - 统一月历格阵（统一左上角日期基线、区分已过安静日与未来日期、遵循温室绿/琥珀/中性色约定）
/// - 右侧标本手记栏支持多抽当日点选切换查看，并针对选中品种直接摆上精选花架
class SproutCalendarTab extends StatefulWidget {
  const SproutCalendarTab({
    super.key,
    required this.garden,
    required this.months,
    required this.activeMonth,
    required this.onSelectMonth,
    required this.onSaveNote,
    required this.onHarvestDay,
    required this.onTogglePin,
    required this.onAddToShelf,
  });

  final SproutGardenSnapshot garden;
  final List<DateTime> months;
  final DateTime activeMonth;
  final ValueChanged<DateTime> onSelectMonth;
  final Future<void> Function(String day, String note) onSaveNote;
  final Future<void> Function(String day, {bool isToday}) onHarvestDay;
  final Future<void> Function(String day, bool nextPinned) onTogglePin;
  final Future<void> Function(
    SproutDaySpecimen specimen, {
    SproutVariety? preferredVariety,
  }) onAddToShelf;

  @override
  State<SproutCalendarTab> createState() => _SproutCalendarTabState();
}

class _SproutCalendarTabState extends State<SproutCalendarTab> {
  String? _selectedDay;
  int? _selectedDrawSlot;
  _CalendarDayFilter _filter = _CalendarDayFilter.all;
  late final TextEditingController _noteCtrl;
  String _boundDay = '';
  bool _savingNote = false;

  @override
  void initState() {
    super.initState();
    _selectedDay = widget.garden.today;
    _noteCtrl = TextEditingController();
    _syncEditorToSelection();
  }

  @override
  void didUpdateWidget(covariant SproutCalendarTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.garden != widget.garden) {
      final spec = _resolveSelectedSpecimen();
      if (spec != null &&
          spec.day == _boundDay &&
          !_savingNote &&
          _noteCtrl.text != spec.note) {
        _noteCtrl.text = spec.note;
      }
      if (spec != null &&
          _selectedDrawSlot != null &&
          !spec.draws.any((d) => d.slot == _selectedDrawSlot)) {
        _selectedDrawSlot = pickPrimaryDayDraw(spec.draws)?.slot;
      }
    }
  }

  @override
  void dispose() {
    _noteCtrl.dispose();
    super.dispose();
  }

  SproutDaySpecimen? _resolveSelectedSpecimen() {
    final target = _selectedDay ?? widget.garden.today;
    for (final d in widget.garden.days) {
      if (d.day == target) return d;
    }
    return widget.garden.todaySpecimen;
  }

  SproutDayDraw? _resolveActiveDraw(SproutDaySpecimen spec) {
    if (spec.draws.isEmpty) return null;
    if (_selectedDrawSlot != null) {
      for (final d in spec.draws) {
        if (d.slot == _selectedDrawSlot) return d;
      }
    }
    return pickPrimaryDayDraw(spec.draws) ?? spec.draws.last;
  }

  void _syncEditorToSelection() {
    final spec = _resolveSelectedSpecimen();
    final dayKey = spec?.day ?? '';
    if (dayKey != _boundDay) {
      _boundDay = dayKey;
      _noteCtrl.text = spec?.note ?? '';
      _selectedDrawSlot =
          spec != null ? pickPrimaryDayDraw(spec.draws)?.slot : null;
    }
  }

  void _selectDay(String dayKey) {
    qingyaHapticSelection();
    setState(() {
      _selectedDay = dayKey;
      _selectedDrawSlot = null;
      _syncEditorToSelection();
    });
  }

  void _jumpToToday() {
    final todayDate = DateTime.tryParse(widget.garden.today);
    if (todayDate != null) {
      for (final m in widget.months) {
        if (m.year == todayDate.year && m.month == todayDate.month) {
          if (m.year != widget.activeMonth.year ||
              m.month != widget.activeMonth.month) {
            widget.onSelectMonth(m);
          }
          break;
        }
      }
    }
    _selectDay(widget.garden.today);
  }

  Future<void> _submitNote(SproutDaySpecimen spec) async {
    setState(() => _savingNote = true);
    try {
      await widget.onSaveNote(spec.day, _noteCtrl.text);
    } finally {
      if (mounted) setState(() => _savingNote = false);
    }
  }

  String _weekdayZh(String dayKey) {
    final dt = DateTime.tryParse(dayKey);
    if (dt == null) return '';
    const labels = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
    return labels[(dt.weekday - 1).clamp(0, 6)];
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final tokens = SproutThemeTokens.of(c);
    final garden = widget.garden;
    final selectedSpec = _resolveSelectedSpecimen();
    if (selectedSpec != null && selectedSpec.day != _boundDay) {
      _boundDay = selectedSpec.day;
      _noteCtrl.text = selectedSpec.note;
      _selectedDrawSlot = pickPrimaryDayDraw(selectedSpec.draws)?.slot;
    }

    final monthIdx = widget.months.indexWhere(
      (m) =>
          m.year == widget.activeMonth.year &&
          m.month == widget.activeMonth.month,
    );
    final byDay = {for (final d in garden.days) d.day: d};
    final firstWeekday = widget.activeMonth.weekday;
    final daysInMonth = DateUtils.getDaysInMonth(
      widget.activeMonth.year,
      widget.activeMonth.month,
    );
    final leadingBlanks = firstWeekday - 1;
    final totalCells = ((leadingBlanks + daysInMonth + 6) ~/ 7) * 7;
    final rowCount = totalCells ~/ 7;

    var monthBlooms = 0;
    var monthActiveDays = 0;
    var monthBloomDays = 0;
    var monthNoteDays = 0;
    var monthBestScore = 0;
    var monthBestDay = '';

    for (var dayNum = 1; dayNum <= daysInMonth; dayNum++) {
      final key =
          '${widget.activeMonth.year.toString().padLeft(4, '0')}-${widget.activeMonth.month.toString().padLeft(2, '0')}-${dayNum.toString().padLeft(2, '0')}';
      final sp = byDay[key];
      if (sp == null) continue;
      if (sp.score > 0) monthActiveDays++;
      if (sp.isBloom) monthBloomDays++;
      if (sp.note.trim().isNotEmpty) monthNoteDays++;
      monthBlooms += sp.effectiveDrawCount;
      if (sp.score > monthBestScore) {
        monthBestScore = sp.score;
        monthBestDay = sp.day;
      }
    }

    final todayDate = DateTime.tryParse(garden.today);
    final viewingTodayMonth = todayDate != null &&
        todayDate.year == widget.activeMonth.year &&
        todayDate.month == widget.activeMonth.month;
    final showBackToToday = garden.todaySpecimen != null &&
        (selectedSpec?.day != garden.today || !viewingTodayMonth);

    const weekLabels = ['一', '二', '三', '四', '五', '六', '日'];

    Widget buildCalendarCard({required bool compact}) {
      final cellHeight = compact ? 58.0 : 68.0;
      final gap = compact ? 5.0 : 6.0;

      Widget buildDayCell(int idx) {
        final dayNum = idx - leadingBlanks + 1;
        if (dayNum < 1 || dayNum > daysInMonth) {
          return SizedBox(height: cellHeight);
        }
        final key =
            '${widget.activeMonth.year.toString().padLeft(4, '0')}-${widget.activeMonth.month.toString().padLeft(2, '0')}-${dayNum.toString().padLeft(2, '0')}';
        final spec = byDay[key];
        final isToday = key == garden.today;
        final isFuture = garden.today.isNotEmpty && key.compareTo(garden.today) > 0;
        final isSelected = selectedSpec?.day == key;
        final hasActivity = spec != null && spec.score > 0;
        final isBloom = spec?.isBloom == true;
        final drawCount = spec?.effectiveDrawCount ?? 0;
        final isDrawPending = spec?.drawPending == true;
        final showMystery = isDrawPending && !isBloom;
        final hasNote = spec != null && spec.note.trim().isNotEmpty;
        final isPinned = spec?.isPinned == true;
        final mutedByFilter = switch (_filter) {
          _CalendarDayFilter.all => false,
          _CalendarDayFilter.bloomOnly => !isBloom,
          _CalendarDayFilter.withNote => !hasNote,
        };

        final Color bg;
        final Border border;
        if (isSelected) {
          bg = Color.lerp(c.cardElevated, c.done, c.isDark ? 0.16 : 0.09)!;
          border = Border.all(
            color: c.done.withValues(alpha: c.isDark ? 0.85 : 0.78),
            width: 1.5,
          );
        } else if (isBloom) {
          bg = Color.lerp(c.card, c.done, c.isDark ? 0.08 : 0.05)!;
          border = Border.all(
            color: c.done.withValues(alpha: c.isDark ? 0.24 : 0.18),
            width: 0.9,
          );
        } else if (isDrawPending) {
          bg = c.working.withValues(alpha: c.isDark ? 0.11 : 0.07);
          border = Border.all(
            color: c.working.withValues(alpha: c.isDark ? 0.34 : 0.26),
            width: 0.9,
          );
        } else if (hasActivity) {
          bg = c.surfaceSubtle.withValues(alpha: c.isDark ? 0.54 : 0.72);
          border = Border.all(color: c.hairline, width: 0.8);
        } else if (isFuture) {
          bg = Colors.transparent;
          border = Border.all(
            color: c.hairline.withValues(alpha: c.isDark ? 0.22 : 0.34),
            width: 0.6,
          );
        } else {
          bg = c.surfaceSubtle.withValues(alpha: c.isDark ? 0.32 : 0.48);
          border = Border.all(
            color: isToday
                ? c.done.withValues(alpha: 0.58)
                : c.hairline.withValues(alpha: c.isDark ? 0.62 : 0.72),
            width: isToday ? 1.1 : 0.75,
          );
        }

        final dayColor = isSelected || isToday
            ? c.done
            : (hasActivity
                ? c.textSecondary
                : (isFuture
                    ? c.textTertiary.withValues(alpha: 0.36)
                    : c.textTertiary.withValues(alpha: 0.90)));

        return Opacity(
          opacity: mutedByFilter ? 0.24 : 1.0,
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
            child: InkWell(
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              hoverColor:
                  spec == null ? Colors.transparent : c.surfaceHover.withValues(alpha: 0.35),
              onTap: spec == null ? null : () => _selectDay(key),
              child: AnimatedContainer(
                duration: QingyaMotion.duration(context, QingyaMotion.micro),
                height: cellHeight,
                padding: EdgeInsets.fromLTRB(
                  compact ? 4 : 6,
                  compact ? 3.5 : 5,
                  compact ? 4 : 6,
                  compact ? 3 : 4.5,
                ),
                decoration: BoxDecoration(
                  color: bg,
                  borderRadius: BorderRadius.circular(QingyaRadius.sm),
                  border: border,
                  boxShadow: isSelected ? c.selectedShadow : null,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Flexible(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  '$dayNum',
                                  style: qingyaMonoStyle(
                                    size: compact ? 10 : 11,
                                    weight: isSelected || isToday
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: dayColor,
                                  ),
                                ),
                                if (isToday && !compact) ...[
                                  const SizedBox(width: 4),
                                  Text(
                                    '今',
                                    style: TextStyle(
                                      fontSize: 9.5,
                                      fontWeight: FontWeight.w600,
                                      color: c.done,
                                      height: 1.0,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                        if (isPinned || hasNote) ...[
                          const SizedBox(width: 2),
                          if (isPinned)
                            Icon(
                              Icons.push_pin_rounded,
                              size: compact ? 8.5 : 9.5,
                              color: c.working,
                            ),
                          if (hasNote) ...[
                            if (isPinned) const SizedBox(width: 2),
                            Container(
                              width: 4.5,
                              height: 4.5,
                              decoration: BoxDecoration(
                                color: c.textSecondary,
                                shape: BoxShape.circle,
                              ),
                            ),
                          ],
                        ],
                      ],
                    ),
                    if (hasActivity)
                      Expanded(
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            Center(
                              child: showMystery
                                  ? QingyaPropArt(
                                      prop: SproutPropKind.mysterySeed,
                                      size: compact ? 24 : 34,
                                    )
                                  : QingyaPlantArt(
                                      stage: spec.stage,
                                      variety: spec.variety,
                                      mood: isBloom
                                          ? SproutMood.done
                                          : SproutMood.idle,
                                      size: compact ? 27 : 36,
                                      glowStrength: isBloom ? 0.24 : 0.06,
                                    ),
                            ),
                            if (drawCount > 1)
                              Positioned(
                                right: 0,
                                bottom: 0,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 4,
                                    vertical: 1,
                                  ),
                                  decoration: BoxDecoration(
                                    color: c.cardElevated.withValues(
                                      alpha: c.isDark ? 0.88 : 0.94,
                                    ),
                                    borderRadius: BorderRadius.circular(
                                      QingyaRadius.xs,
                                    ),
                                    border: Border.all(
                                      color: c.hairline,
                                      width: 0.6,
                                    ),
                                  ),
                                  child: Text(
                                    '×$drawCount',
                                    textScaler: TextScaler.noScaling,
                                    style: qingyaMonoStyle(
                                      size: 9.5,
                                      weight: FontWeight.w700,
                                      color: drawCount >= kSproutMaxDailyDraws
                                          ? c.working
                                          : c.textSecondary,
                                    ),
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
        );
      }

      return DashboardCard(
        padding: EdgeInsets.all(compact ? 14 : 18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 12,
              runSpacing: 8,
              children: [
                Wrap(
                  spacing: 10,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.calendar_today_outlined,
                          size: 16,
                          color: c.textSecondary,
                        ),
                        const SizedBox(width: 7),
                        Text(
                          '花圃日历',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
                          ),
                        ),
                      ],
                    ),
                    Text(
                      '本月 $monthBlooms 朵',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: monthBlooms > 0 ? c.done : c.textTertiary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                    Text(
                      '$monthActiveDays 天活跃',
                      style: TextStyle(
                        fontSize: 12,
                        color: c.textTertiary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ],
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (showBackToToday) ...[
                      SproutCareChipButton(
                        icon: Icons.today_rounded,
                        label: '今天',
                        accent: c.done,
                        onTap: _jumpToToday,
                      ),
                      const SizedBox(width: 8),
                    ],
                    Container(
                      height: 34,
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      decoration: BoxDecoration(
                        color: c.surfaceSubtle.withValues(
                          alpha: c.isDark ? 0.62 : 0.80,
                        ),
                        borderRadius: BorderRadius.circular(QingyaRadius.sm),
                        border: Border.all(color: c.hairline, width: 0.8),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _MonthStepButton(
                            icon: Icons.chevron_left_rounded,
                            tooltip: '上个月',
                            onTap: monthIdx > 0
                                ? () => widget
                                    .onSelectMonth(widget.months[monthIdx - 1])
                                : null,
                          ),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                            child: Text(
                              '${widget.activeMonth.year}.${widget.activeMonth.month.toString().padLeft(2, '0')}',
                              style: qingyaMonoStyle(
                                size: 12.5,
                                weight: FontWeight.w600,
                                color: c.textPrimary,
                              ),
                            ),
                          ),
                          _MonthStepButton(
                            icon: Icons.chevron_right_rounded,
                            tooltip: '下个月',
                            onTap: monthIdx >= 0 &&
                                    monthIdx < widget.months.length - 1
                                ? () => widget
                                    .onSelectMonth(widget.months[monthIdx + 1])
                                : null,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerLeft,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SegmentedToggle<_CalendarDayFilter>(
                  compact: true,
                  value: _filter,
                  options: [
                    (_CalendarDayFilter.all, '全部日期'),
                    (_CalendarDayFilter.bloomOnly, '仅看开花 ($monthBloomDays)'),
                    (_CalendarDayFilter.withNote, '有手记 ($monthNoteDays)'),
                  ],
                  onChanged: (next) => setState(() => _filter = next),
                ),
              ),
            ),
            const SizedBox(height: 12),
            const QingyaDashedDivider(),
            const SizedBox(height: 10),
            Row(
              children: [
                for (var i = 0; i < weekLabels.length; i++)
                  Expanded(
                    child: Padding(
                      padding: EdgeInsets.only(left: compact ? 4 : 6),
                      child: Text(
                        weekLabels[i],
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                          color: i >= 5
                              ? c.textTertiary.withValues(alpha: 0.72)
                              : c.textTertiary,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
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
            const SizedBox(height: 14),
            Divider(height: 1, color: c.divider),
            const SizedBox(height: 10),
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 12,
              runSpacing: 6,
              children: [
                Wrap(
                  spacing: 14,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    _CalendarLegendItem(
                      swatch: c.done.withValues(alpha: 0.75),
                      label: '开花',
                    ),
                    _CalendarLegendItem(
                      swatch: c.working.withValues(alpha: 0.78),
                      label: '待抽花',
                    ),
                    _CalendarLegendItem(
                      swatch: c.textSecondary,
                      label: '有手记',
                      isDot: true,
                    ),
                  ],
                ),
                if (monthBestScore > 0)
                  Text(
                    '本月峰值 $monthBestScore 分${monthBestDay.length >= 10 ? ' (${monthBestDay.substring(5).replaceAll('-', '.')})' : ''}',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: c.textTertiary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
              ],
            ),
          ],
        ),
      );
    }

    Widget buildDayInspectorCard() {
      if (selectedSpec == null) {
        return DashboardCard(
          padding: const EdgeInsets.symmetric(vertical: 36, horizontal: 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Opacity(
                opacity: 0.7,
                child: QingyaPropArt(
                  prop: SproutPropKind.almanac,
                  size: 40,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                '点选日历中的活跃日期查看标本与手记',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: c.textSecondary),
              ),
            ],
          ),
        );
      }

      final s = selectedSpec;
      final isToday = s.day == garden.today;
      final weekday = _weekdayZh(s.day);
      final pot = garden.profile.equippedPot;
      final activeDraw = _resolveActiveDraw(s);
      final activeVariety = activeDraw?.variety ?? s.variety;
      final activeTitle = activeVariety?.labelZh ?? s.displayName;
      final activePoem = activeVariety?.poemZh ?? s.stage.descriptionZh;

      return DashboardCard(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 10,
              runSpacing: 6,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      s.day,
                      style: qingyaMonoStyle(
                        size: 12.5,
                        weight: FontWeight.w600,
                        color: c.textSecondary,
                      ),
                    ),
                    if (weekday.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      Text(
                        weekday,
                        style: TextStyle(fontSize: 12, color: c.textTertiary),
                      ),
                    ],
                    if (isToday) ...[
                      const SizedBox(width: 7),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: c.doneSoft,
                          borderRadius: BorderRadius.circular(QingyaRadius.xs),
                        ),
                        child: Text(
                          '今天',
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            color: c.done,
                            height: 1.1,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                if (s.isPinned || s.isHarvested)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (s.isPinned) ...[
                        Icon(
                          Icons.push_pin_rounded,
                          size: 12,
                          color: c.working,
                        ),
                        const SizedBox(width: 3),
                        Text(
                          '置顶',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: c.working,
                          ),
                        ),
                        if (s.isHarvested) const SizedBox(width: 10),
                      ],
                      if (s.isHarvested) ...[
                        const QingyaPropArt(
                          prop: SproutPropKind.harvestSeal,
                          size: 13.5,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          '已收录',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: c.done,
                          ),
                        ),
                      ],
                    ],
                  ),
              ],
            ),
            const SizedBox(height: 14),
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Container(
                  width: 88,
                  height: 88,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        tokens.alcoveBg,
                        c.surfaceSubtle.withValues(
                          alpha: c.isDark ? 0.35 : 0.55,
                        ),
                      ],
                    ),
                    borderRadius: BorderRadius.circular(QingyaRadius.md),
                    border: Border.all(color: c.hairline, width: 0.8),
                  ),
                  child: AnimatedSwitcher(
                    duration: QingyaMotion.duration(context, QingyaMotion.fast),
                    child: (s.drawPending && activeVariety == null)
                        ? const QingyaPropArt(
                            key: ValueKey('mystery'),
                            prop: SproutPropKind.mysterySeed,
                            size: 56,
                          )
                        : QingyaPottedSprout(
                            key: ValueKey(
                              '${s.day}-${activeVariety?.name ?? s.stage.name}',
                            ),
                            stage: activeVariety != null
                                ? SproutStage.bloom
                                : s.stage,
                            variety: activeVariety,
                            pot: pot,
                            mood:
                                s.isBloom ? SproutMood.done : SproutMood.idle,
                            size: 76,
                          ),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            activeTitle,
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w700,
                              color: c.textPrimary,
                              letterSpacing: -0.3,
                              height: 1.2,
                            ),
                          ),
                          if (activeVariety != null)
                            SproutRarityBadge(rarity: activeVariety.rarity),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        activePoem,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          height: 1.48,
                          color: c.textSecondary,
                        ),
                      ),
                      if (s.topProject.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            Icon(
                              Icons.folder_outlined,
                              size: 12.5,
                              color: c.textTertiary,
                            ),
                            const SizedBox(width: 4),
                            Expanded(
                              child: Text(
                                s.topProject,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: c.textTertiary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
            if (s.draws.length > 1) ...[
              const SizedBox(height: 16),
              Row(
                children: [
                  Text(
                    '当日收获',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: c.textSecondary,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    '共 ${s.draws.length} 株 · 点选切换',
                    style: TextStyle(fontSize: 11, color: c.textTertiary),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  for (var i = 0; i < s.draws.length; i++) ...[
                    if (i > 0) const SizedBox(width: 8),
                    Expanded(
                      child: _DayDrawSlotTile(
                        draw: s.draws[i],
                        selected: activeDraw?.slot == s.draws[i].slot,
                        onTap: () {
                          qingyaHapticSelection();
                          setState(() => _selectedDrawSlot = s.draws[i].slot);
                        },
                      ),
                    ),
                  ],
                ],
              ),
            ],
            const SizedBox(height: 16),
            const QingyaDashedDivider(),
            const SizedBox(height: 13),
            Row(
              children: [
                _MiniDayMetric(label: '成长分', value: '${s.score}'),
                _MetricHairline(),
                _MiniDayMetric(
                  label: '当日用量',
                  value: formatTokens(s.realUsage, empty: '0'),
                ),
                _MetricHairline(),
                _MiniDayMetric(label: '调用', value: '${s.eventCount}'),
                _MetricHairline(),
                _MiniDayMetric(
                  label: '缓存命中',
                  value: s.cacheHitRate == null
                      ? '—'
                      : '${(s.cacheHitRate! * 100).round()}%',
                ),
              ],
            ),
            const SizedBox(height: 13),
            const QingyaDashedDivider(),
            const SizedBox(height: 14),
            ValueListenableBuilder<TextEditingValue>(
              valueListenable: _noteCtrl,
              builder: (context, noteVal, _) {
                final isDirty = noteVal.text != s.note;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.edit_note_rounded,
                          size: 15,
                          color: c.textSecondary,
                        ),
                        const SizedBox(width: 5),
                        Text(
                          '当日开发手记',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: c.textSecondary,
                          ),
                        ),
                        const Spacer(),
                        Text(
                          '${noteVal.text.length} / 140',
                          style: qingyaMonoStyle(
                            size: 11,
                            color: isDirty ? c.done : c.textTertiary,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _noteCtrl,
                      maxLength: 140,
                      minLines: 4,
                      maxLines: 5,
                      textAlignVertical: TextAlignVertical.top,
                      buildCounter: (
                        _, {
                        required currentLength,
                        required isFocused,
                        maxLength,
                      }) =>
                          null,
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.5,
                        color: c.textPrimary,
                      ),
                      decoration: InputDecoration(
                        hintText: '记一句今天推进的事情或灵感…',
                        hintStyle: TextStyle(
                          fontSize: 12.5,
                          color: c.textTertiary,
                        ),
                        filled: true,
                        fillColor: c.surfaceSubtle.withValues(
                          alpha: c.isDark ? 0.48 : 0.64,
                        ),
                        contentPadding: const EdgeInsets.all(12),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(QingyaRadius.sm),
                          borderSide: BorderSide(color: c.hairline, width: 0.9),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(QingyaRadius.sm),
                          borderSide: BorderSide(
                            color: c.done.withValues(alpha: 0.72),
                            width: 1.2,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            if (s.isBloom && !s.isHarvested)
                              SproutCareChipButton(
                                icon: Icons.verified_outlined,
                                label: '火漆收录',
                                highlighted: true,
                                accent: c.working,
                                onTap: _savingNote
                                    ? null
                                    : () => widget.onHarvestDay(
                                          s.day,
                                          isToday: isToday,
                                        ),
                              ),
                            if (s.isBloom)
                              SproutCareChipButton(
                                icon: Icons.yard_outlined,
                                label: '摆上花架',
                                onTap: _savingNote
                                    ? null
                                    : () => widget.onAddToShelf(
                                          s,
                                          preferredVariety: activeVariety,
                                        ),
                              ),
                            if (s.isBloom)
                              SproutCareChipButton(
                                icon: s.isPinned
                                    ? Icons.push_pin_rounded
                                    : Icons.push_pin_outlined,
                                label: s.isPinned ? '已置顶' : '置顶',
                                highlighted: s.isPinned,
                                accent: c.working,
                                onTap: _savingNote
                                    ? null
                                    : () => widget.onTogglePin(
                                          s.day,
                                          !s.isPinned,
                                        ),
                              ),
                          ],
                        ),
                        FilledButton(
                          onPressed: _savingNote ? null : () => _submitNote(s),
                          style: FilledButton.styleFrom(
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            minimumSize: const Size(0, 34),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 0,
                            ),
                            backgroundColor: isDirty
                                ? c.done
                                : c.surfaceSubtle.withValues(
                                    alpha: c.isDark ? 0.85 : 0.92,
                                  ),
                            foregroundColor:
                                isDirty ? Colors.white : c.textSecondary,
                            side: isDirty
                                ? BorderSide.none
                                : BorderSide(color: c.hairline, width: 0.9),
                            textStyle: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          child: Text(_savingNote ? '保存中…' : '保存手记'),
                        ),
                      ],
                    ),
                  ],
                );
              },
            ),
          ],
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final split = constraints.maxWidth >= 920;
        if (!split) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              buildCalendarCard(compact: constraints.maxWidth < 520),
              const SizedBox(height: 14),
              buildDayInspectorCard(),
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(flex: 14, child: buildCalendarCard(compact: false)),
            const SizedBox(width: 18),
            Expanded(flex: 10, child: buildDayInspectorCard()),
          ],
        );
      },
    );
  }
}

class _MonthStepButton extends StatelessWidget {
  const _MonthStepButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final disabled = onTap == null;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(QingyaRadius.xs),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(QingyaRadius.xs),
          child: SizedBox(
            width: 26,
            height: 26,
            child: Icon(
              icon,
              size: 18,
              color: disabled
                  ? c.textTertiary.withValues(alpha: 0.4)
                  : c.textSecondary,
            ),
          ),
        ),
      ),
    );
  }
}

class _CalendarLegendItem extends StatelessWidget {
  const _CalendarLegendItem({
    required this.swatch,
    required this.label,
    this.isDot = false,
  });

  final Color swatch;
  final String label;
  final bool isDot;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: isDot ? 5.5 : 8,
          height: isDot ? 5.5 : 8,
          decoration: BoxDecoration(
            color: swatch,
            shape: isDot ? BoxShape.circle : BoxShape.rectangle,
            borderRadius: isDot ? null : BorderRadius.circular(2.5),
          ),
        ),
        const SizedBox(width: 5),
        Text(
          label,
          style: TextStyle(fontSize: 11.5, color: c.textTertiary),
        ),
      ],
    );
  }
}

class _DayDrawSlotTile extends StatelessWidget {
  const _DayDrawSlotTile({
    required this.draw,
    required this.selected,
    required this.onTap,
  });

  final SproutDayDraw draw;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final rarityColor = SproutThemeTokens.rarityColor(c, draw.variety.rarity);
    return QingyaTapScale(
      onTap: onTap,
      pressedScale: 0.97,
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          hoverColor: c.surfaceHover.withValues(alpha: 0.4),
          child: AnimatedContainer(
            duration: QingyaMotion.duration(context, QingyaMotion.fast),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
            decoration: BoxDecoration(
              color: selected
                  ? c.cardElevated
                  : c.surfaceSubtle.withValues(alpha: c.isDark ? 0.52 : 0.72),
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              border: Border.all(
                color: selected
                    ? rarityColor.withValues(alpha: c.isDark ? 0.58 : 0.46)
                    : c.hairline,
                width: selected ? 1.15 : 0.8,
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                QingyaPlantArt(
                  stage: SproutStage.bloom,
                  variety: draw.variety,
                  mood: SproutMood.done,
                  size: 32,
                  glowStrength: selected ? 0.24 : 0.10,
                ),
                const SizedBox(height: 5),
                Text(
                  draw.variety.labelZh,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected ? c.textPrimary : c.textSecondary,
                  ),
                ),
                const SizedBox(height: 2),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 5,
                      height: 5,
                      decoration: BoxDecoration(
                        color: rarityColor.withValues(
                          alpha: selected ? 0.92 : 0.55,
                        ),
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        '第 ${draw.slot} 抽',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10.5,
                          color: c.textTertiary,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _MetricHairline extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      width: 1,
      height: 24,
      color: c.divider,
    );
  }
}

class _MiniDayMetric extends StatelessWidget {
  const _MiniDayMetric({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Expanded(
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
              letterSpacing: -0.2,
              fontFeatures: kTabularFigures,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            label,
            style: TextStyle(fontSize: 11.5, color: c.textSecondary),
          ),
        ],
      ),
    );
  }
}
