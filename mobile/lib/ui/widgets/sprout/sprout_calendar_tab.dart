import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/sprout_garden.dart';
import '../../../domain/sprout_growth.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../common/glass_surface.dart';
import '../common/sprout_art.dart';
import 'sprout_theme_tokens.dart';

enum _CalendarDayFilter { all, bloomOnly, withNote }

/// 花圃日历与手记日志页签：
/// - 宽裕月历矩阵（桌面 62px 格高 / 手机 52px 格高），支持月份切换与筛选
/// - 桌面端右侧常驻当日标本详情与手记编辑面板，点选日期直接联动，无需反复开关弹窗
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
  final Future<void> Function(SproutDaySpecimen specimen) onAddToShelf;

  @override
  State<SproutCalendarTab> createState() => _SproutCalendarTabState();
}

class _SproutCalendarTabState extends State<SproutCalendarTab> {
  String? _selectedDay;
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

  void _syncEditorToSelection() {
    final spec = _resolveSelectedSpecimen();
    final dayKey = spec?.day ?? '';
    if (dayKey != _boundDay) {
      _boundDay = dayKey;
      _noteCtrl.text = spec?.note ?? '';
    }
  }

  void _selectDay(String dayKey) {
    qingyaHapticSelection();
    setState(() {
      _selectedDay = dayKey;
      _syncEditorToSelection();
    });
  }

  Future<void> _submitNote(SproutDaySpecimen spec) async {
    setState(() => _savingNote = true);
    try {
      await widget.onSaveNote(spec.day, _noteCtrl.text);
    } finally {
      if (mounted) setState(() => _savingNote = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final garden = widget.garden;
    final selectedSpec = _resolveSelectedSpecimen();
    if (selectedSpec != null && selectedSpec.day != _boundDay) {
      _boundDay = selectedSpec.day;
      _noteCtrl.text = selectedSpec.note;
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

    int monthBlooms = 0;
    int monthActiveDays = 0;
    for (var dayNum = 1; dayNum <= daysInMonth; dayNum++) {
      final key =
          '${widget.activeMonth.year.toString().padLeft(4, '0')}-${widget.activeMonth.month.toString().padLeft(2, '0')}-${dayNum.toString().padLeft(2, '0')}';
      final sp = byDay[key];
      if (sp != null && sp.score > 0) monthActiveDays++;
      monthBlooms += sp?.effectiveDrawCount ?? 0;
    }

    const weekLabels = ['一', '二', '三', '四', '五', '六', '日'];

    Widget buildCalendarCard({required bool compact}) {
      final cellHeight = compact ? 52.0 : 62.0;
      final gap = compact ? 5.0 : 6.0;

      Widget buildDayCell(int idx) {
        final dayNum = idx - leadingBlanks + 1;
        if (dayNum < 1 || dayNum > daysInMonth) {
          return const SizedBox.shrink();
        }
        final key =
            '${widget.activeMonth.year.toString().padLeft(4, '0')}-${widget.activeMonth.month.toString().padLeft(2, '0')}-${dayNum.toString().padLeft(2, '0')}';
        final spec = byDay[key];
        final isToday = key == garden.today;
        final isSelected = selectedSpec?.day == key;
        final hasActivity = spec != null && spec.score > 0;
        final isBloom = spec?.isBloom == true;
        final drawCount = spec?.effectiveDrawCount ?? 0;
        final isDrawPending = spec?.drawPending == true;
        final showMystery = isDrawPending && !isBloom;
        final mutedByFilter = switch (_filter) {
          _CalendarDayFilter.all => false,
          _CalendarDayFilter.bloomOnly => !isBloom,
          _CalendarDayFilter.withNote => (spec?.note.trim().isEmpty ?? true),
        };

        final bg = isSelected
            ? c.primarySoft.withValues(alpha: c.isDark ? 0.34 : 0.52)
            : (isBloom
                ? c.done.withValues(alpha: c.isDark ? 0.14 : 0.08)
                : (isDrawPending
                    ? c.working.withValues(alpha: c.isDark ? 0.14 : 0.09)
                    : (hasActivity
                        ? c.surfaceSubtle.withValues(
                            alpha: c.isDark ? 0.65 : 0.80,
                          )
                        : Colors.transparent)));

        final border = isSelected
            ? Border.all(color: c.primary, width: 1.5)
            : (isToday
                ? Border.all(
                    color: c.primary.withValues(alpha: 0.65),
                    width: 1.1,
                  )
                : (isBloom
                    ? Border.all(
                        color: c.done.withValues(alpha: c.isDark ? 0.24 : 0.16),
                        width: 0.8,
                      )
                    : null));

        return Opacity(
          opacity: mutedByFilter ? 0.28 : 1.0,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              onTap: spec == null ? null : () => _selectDay(key),
              child: Container(
                height: cellHeight,
                padding: EdgeInsets.fromLTRB(
                  compact ? 2.5 : 5,
                  compact ? 3 : 4,
                  compact ? 2.5 : 5,
                  compact ? 2 : 3,
                ),
                decoration: BoxDecoration(
                  color: bg,
                  borderRadius: BorderRadius.circular(QingyaRadius.sm),
                  border: border,
                ),
                child: hasActivity
                    ? Column(
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  alignment: Alignment.centerLeft,
                                  child: Text(
                                    '$dayNum',
                                    style: qingyaMonoStyle(
                                      size: compact ? 10 : 11,
                                      weight: isToday || isSelected
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                      color: isToday || isSelected
                                          ? c.primary
                                          : c.textSecondary,
                                    ),
                                  ),
                                ),
                              ),
                              if (spec.note.isNotEmpty) ...[
                                const SizedBox(width: 2),
                                Container(
                                  width: 4.5,
                                  height: 4.5,
                                  decoration: BoxDecoration(
                                    color: c.primary,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                              ],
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
                                          size: compact ? 24 : 28,
                                        )
                                      : QingyaPlantArt(
                                          stage: spec.stage,
                                          variety: spec.variety,
                                          mood: isBloom
                                              ? SproutMood.done
                                              : SproutMood.idle,
                                          size: compact ? 25 : 30,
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
                                      style: qingyaMonoStyle(
                                        size: 9.5,
                                        weight: FontWeight.w700,
                                        color: c.working,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ],
                      )
                    : Center(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            '$dayNum',
                            style: qingyaMonoStyle(
                              size: 11.5,
                              weight: isToday || isSelected
                                  ? FontWeight.w700
                                  : FontWeight.w400,
                              color: isToday || isSelected
                                  ? c.primary
                                  : c.textTertiary.withValues(alpha: 0.7),
                            ),
                          ),
                        ),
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
              spacing: 10,
              runSpacing: 8,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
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
                    SproutTagPill(
                      text: '$monthBlooms 朵 · $monthActiveDays 天活跃',
                      color: monthBlooms > 0 ? c.done : c.textTertiary,
                      softColor: monthBlooms > 0 ? c.doneSoft : c.surfaceSubtle,
                    ),
                  ],
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      onPressed: monthIdx > 0
                          ? () => widget.onSelectMonth(widget.months[monthIdx - 1])
                          : null,
                      icon: const Icon(Icons.chevron_left_rounded, size: 19),
                      tooltip: '上个月',
                    ),
                    Text(
                      '${widget.activeMonth.year}.${widget.activeMonth.month.toString().padLeft(2, '0')}',
                      style: qingyaMonoStyle(
                        size: 13,
                        weight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      onPressed: monthIdx >= 0 &&
                              monthIdx < widget.months.length - 1
                          ? () => widget.onSelectMonth(widget.months[monthIdx + 1])
                          : null,
                      icon: const Icon(Icons.chevron_right_rounded, size: 19),
                      tooltip: '下个月',
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilterPill(
                  label: '全部日期',
                  selected: _filter == _CalendarDayFilter.all,
                  onTap: () => setState(() => _filter = _CalendarDayFilter.all),
                ),
                FilterPill(
                  label: '仅看开花',
                  selected: _filter == _CalendarDayFilter.bloomOnly,
                  onTap: () =>
                      setState(() => _filter = _CalendarDayFilter.bloomOnly),
                ),
                FilterPill(
                  label: '有手记',
                  selected: _filter == _CalendarDayFilter.withNote,
                  onTap: () =>
                      setState(() => _filter = _CalendarDayFilter.withNote),
                ),
              ],
            ),
            const SizedBox(height: 12),
            const QingyaDashedDivider(),
            const SizedBox(height: 10),
            Row(
              children: [
                for (final w in weekLabels)
                  Expanded(
                    child: Center(
                      child: Text(
                        w,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: c.textTertiary,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 6),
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
      );
    }

    Widget buildDayInspectorCard() {
      if (selectedSpec == null) {
        return DashboardCard(
          padding: const EdgeInsets.all(24),
          child: Center(
            child: Text(
              '点选日历中的任意日期查看标本与手记',
              style: TextStyle(fontSize: 13, color: c.textSecondary),
            ),
          ),
        );
      }
      final s = selectedSpec;
      final isToday = s.day == garden.today;
      final pot = garden.profile.equippedPot;
      return DashboardCard(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Container(
                  width: 78,
                  height: 78,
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
                          size: 56,
                        )
                      : QingyaPottedSprout(
                          stage: s.stage,
                          variety: s.variety,
                          pot: pot,
                          mood: s.isBloom ? SproutMood.done : SproutMood.idle,
                          size: 68,
                        ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        s.day,
                        style: qingyaMonoStyle(
                          size: 12,
                          weight: FontWeight.w600,
                          color: isToday ? c.primary : c.textTertiary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            s.displayName,
                            style: TextStyle(
                              fontSize: 16.5,
                              fontWeight: FontWeight.w700,
                              color: c.textPrimary,
                            ),
                          ),
                          if (s.variety != null)
                            SproutRarityBadge(rarity: s.variety!.rarity),
                          if (s.isHarvested)
                            SproutTagPill(
                              text: '已收录',
                              color: c.done,
                              softColor: c.doneSoft,
                            ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        s.variety?.poemZh ?? s.stage.descriptionZh,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.42,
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
                        fontSize: 12,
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
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    s.draws[i].variety.labelZh,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
                                      color: c.textPrimary,
                                    ),
                                  ),
                                  Text(
                                    '第 ${s.draws[i].slot} 抽',
                                    style: TextStyle(
                                      fontSize: 10.5,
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
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(QingyaRadius.md),
              ),
              child: Row(
                children: [
                  _MiniDayMetric(label: '成长分', value: '${s.score}'),
                  _MiniDayMetric(
                    label: '当日用量',
                    value: formatTokens(s.realUsage, empty: '0'),
                  ),
                  _MiniDayMetric(label: '调用', value: '${s.eventCount}'),
                  _MiniDayMetric(
                    label: '缓存命中',
                    value: s.cacheHitRate == null
                        ? '—'
                        : '${(s.cacheHitRate! * 100).round()}%',
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: _noteCtrl,
              maxLength: 140,
              maxLines: 3,
              decoration: InputDecoration(
                labelText: '当日开发手记',
                hintText: '记一句今天推进的事情或灵感…',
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
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    if (s.isBloom && !s.isHarvested)
                      OutlinedButton.icon(
                        onPressed: _savingNote
                            ? null
                            : () => widget.onHarvestDay(s.day, isToday: isToday),
                        icon: const QingyaPropArt(
                          prop: SproutPropKind.harvestSeal,
                          size: 15,
                        ),
                        label: const Text('火漆收录'),
                      ),
                    if (s.isBloom)
                      OutlinedButton.icon(
                        onPressed: _savingNote
                            ? null
                            : () => widget.onAddToShelf(s),
                        icon: const Icon(Icons.yard_outlined, size: 15),
                        label: const Text('摆上花架'),
                      ),
                    if (s.isBloom)
                      OutlinedButton.icon(
                        onPressed: _savingNote
                            ? null
                            : () => widget.onTogglePin(s.day, !s.isPinned),
                        icon: Icon(
                          s.isPinned
                              ? Icons.push_pin_rounded
                              : Icons.push_pin_outlined,
                          size: 14,
                          color: s.isPinned ? c.working : null,
                        ),
                        label: Text(s.isPinned ? '已置顶' : '置顶'),
                      ),
                  ],
                ),
                FilledButton(
                  onPressed: _savingNote ? null : () => _submitNote(s),
                  child: Text(_savingNote ? '保存中…' : '保存手记'),
                ),
              ],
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
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: c.textPrimary,
              fontFeatures: kTabularFigures,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            label,
            style: TextStyle(fontSize: 11, color: c.textTertiary),
          ),
        ],
      ),
    );
  }
}
