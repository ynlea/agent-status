import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../data/repo/live_refresh_coordinator.dart';
import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import '../common/dashboard_card.dart';

/// 轻芽工作节律（24 小时昼夜星盘 + 四时段拆解）：
/// - 采用「左星盘 + 右四时段/七环导航」构图，与左侧活跃日历彻底区分视觉形态
/// - 7 道同心环由外向内对应周一至周日（工作日与周末之间以虚线分隔），12 点在顶、00 点在底
/// - 按月光(00–05) / 晨露(06–11) / 晴午(12–17) / 暮色(18–23) 四段光色映射 24 小时昼夜节律
/// - 整块星盘由单个 CustomPaint 绘制与极坐标反算命中，零单格组件膨胀
class RhythmGridCard extends StatefulWidget {
  const RhythmGridCard({
    super.key,
    required this.hourlyData,
    this.isDesktop,
    this.expandHeight = false,
    this.onSelectCell,
    this.onSelectWeekday,
    this.onSelectHour,
  });

  final UsageBreakdown? hourlyData;
  final bool? isDesktop;
  final bool expandHeight;
  final void Function(int weekday, int hour)? onSelectCell;
  final void Function(int weekday)? onSelectWeekday;
  final void Function(int hour)? onSelectHour;

  @override
  State<RhythmGridCard> createState() => _RhythmGridCardState();
}

typedef _RhythmFocus = ({int? day, int? hour, int? phase});

const _kEmptyFocus = (day: null, hour: null, phase: null);

class _PhaseMeta {
  const _PhaseMeta({
    required this.name,
    required this.range,
    required this.chronotype,
    required this.hours,
  });

  final String name;
  final String range;
  final String chronotype;
  final List<int> hours;
}

const _kPhases = <_PhaseMeta>[
  _PhaseMeta(
    name: '晨露',
    range: '06–11',
    chronotype: '晨露早起',
    hours: [6, 7, 8, 9, 10, 11],
  ),
  _PhaseMeta(
    name: '晴午',
    range: '12–17',
    chronotype: '午后高能',
    hours: [12, 13, 14, 15, 16, 17],
  ),
  _PhaseMeta(
    name: '暮色',
    range: '18–23',
    chronotype: '暮色深耕',
    hours: [18, 19, 20, 21, 22, 23],
  ),
  _PhaseMeta(
    name: '月光',
    range: '00–05',
    chronotype: '月光夜猫',
    hours: [0, 1, 2, 3, 4, 5],
  ),
];

int _phaseIndexForHour(int hour) {
  if (hour >= 6 && hour <= 11) return 0;
  if (hour >= 12 && hour <= 17) return 1;
  if (hour >= 18 && hour <= 23) return 2;
  return 3;
}

Color _phaseColor(QingyaPalette c, int phaseIdx) => switch (phaseIdx) {
      0 => c.circadianMorning,
      1 => c.circadianNoon,
      2 => c.circadianEvening,
      _ => c.circadianNight,
    };

class _RhythmGridCardState extends State<RhythmGridCard> {
  static const _dayNames = ['一', '二', '三', '四', '五', '六', '日'];

  // 桌面端悬停走 ValueNotifier 局部重绘；移动端点击走预览-再下钻。
  final ValueNotifier<_RhythmFocus> _hover =
      ValueNotifier<_RhythmFocus>(_kEmptyFocus);
  _RhythmFocus _mobileSelected = _kEmptyFocus;

  UsageBreakdown? _cachedData;
  late List<List<int>> _usageGrid;
  late List<List<int>> _eventsGrid;
  late List<int> _daySums;
  late List<int> _phaseSums;
  late List<int> _phasePeakHours;
  int _totalUsage = 0;
  int _workdayUsage = 0;
  int _peakVal = 0;
  int _peakDay = -1;
  int _peakHour = -1;
  int _dominantPhase = 1;

  @override
  void initState() {
    super.initState();
    _rebuildGrid(force: true);
  }

  @override
  void didUpdateWidget(covariant RhythmGridCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.hourlyData, widget.hourlyData)) {
      _rebuildGrid(force: true);
    }
  }

  @override
  void dispose() {
    _hover.dispose();
    super.dispose();
  }

  DateTime? _parseHourKey(String raw) {
    final s = raw.trim().replaceFirst(' ', 'T');
    if (s.length < 13) return null;
    final y = int.tryParse(s.substring(0, 4));
    final m = int.tryParse(s.substring(5, 7));
    final d = int.tryParse(s.substring(8, 10));
    final h = int.tryParse(s.substring(11, 13));
    if (y == null || m == null || d == null || h == null) return null;
    return DateTime(y, m, d, h);
  }

  void _rebuildGrid({bool force = false}) {
    if (!force && identical(_cachedData, widget.hourlyData)) return;
    _cachedData = widget.hourlyData;

    final usageGrid = List.generate(7, (_) => List<int>.filled(24, 0));
    final eventsGrid = List.generate(7, (_) => List<int>.filled(24, 0));

    for (final g
        in widget.hourlyData?.groups ?? const <UsageBreakdownGroup>[]) {
      final dt = _parseHourKey(g.key);
      if (dt == null) continue;
      final d = (dt.weekday - 1).clamp(0, 6);
      final h = dt.hour.clamp(0, 23);
      usageGrid[d][h] += g.metrics.realUsage;
      eventsGrid[d][h] += g.metrics.eventCount;
    }

    final daySums = List<int>.filled(7, 0);
    final hourSums = List<int>.filled(24, 0);
    final phaseSums = List<int>.filled(4, 0);
    var totalUsage = 0;
    var workdayUsage = 0;
    var peakVal = 0;
    var peakDay = -1;
    var peakHour = -1;

    for (var d = 0; d < 7; d++) {
      for (var h = 0; h < 24; h++) {
        final v = usageGrid[d][h];
        if (v <= 0) continue;
        daySums[d] += v;
        hourSums[h] += v;
        phaseSums[_phaseIndexForHour(h)] += v;
        totalUsage += v;
        if (d < 5) workdayUsage += v;
        if (v > peakVal) {
          peakVal = v;
          peakDay = d;
          peakHour = h;
        }
      }
    }

    var dominantPhase = 1;
    var dominantSum = -1;
    final phasePeakHours = List<int>.filled(4, 12);
    for (var p = 0; p < 4; p++) {
      if (phaseSums[p] > dominantSum) {
        dominantSum = phaseSums[p];
        dominantPhase = p;
      }
      var bestH = _kPhases[p].hours.first;
      var bestV = -1;
      for (final h in _kPhases[p].hours) {
        if (hourSums[h] > bestV) {
          bestV = hourSums[h];
          bestH = h;
        }
      }
      phasePeakHours[p] = bestH;
    }

    _usageGrid = usageGrid;
    _eventsGrid = eventsGrid;
    _daySums = daySums;
    _phaseSums = phaseSums;
    _phasePeakHours = phasePeakHours;
    _totalUsage = totalUsage;
    _workdayUsage = workdayUsage;
    _peakVal = peakVal;
    _peakDay = peakDay;
    _peakHour = peakHour;
    _dominantPhase = dominantPhase;
  }

  bool _hasFocus(_RhythmFocus f) =>
      f.day != null || f.hour != null || f.phase != null;

  bool _sameFocus(_RhythmFocus a, _RhythmFocus b) =>
      a.day == b.day && a.hour == b.hour && a.phase == b.phase;

  void _setHover(_RhythmFocus next) {
    if (_sameFocus(_hover.value, next)) return;
    _hover.value = next;
  }

  String _summaryFor(_RhythmFocus f) {
    final day = f.day;
    final hour = f.hour;
    final phase = f.phase;
    if (day != null && hour != null) {
      final v = _usageGrid[day][hour];
      final ev = _eventsGrid[day][hour];
      final ph = _kPhases[_phaseIndexForHour(hour)].name;
      return '周${_dayNames[day]} ${hour.toString().padLeft(2, '0')}:00（$ph）· '
          '${v > 0 ? '${formatTokens(v, empty: '0')} · $ev 次' : '无记录'}';
    }
    if (day != null) {
      var sumE = 0;
      for (var h = 0; h < 24; h++) {
        sumE += _eventsGrid[day][h];
      }
      final sumV = _daySums[day];
      return '每周${_dayNames[day]} · '
          '${sumV > 0 ? '${formatTokens(sumV, empty: '0')} · $sumE 次' : '无记录'}';
    }
    if (hour != null) {
      var sumV = 0;
      var sumE = 0;
      for (var d = 0; d < 7; d++) {
        sumV += _usageGrid[d][hour];
        sumE += _eventsGrid[d][hour];
      }
      final ph = _kPhases[_phaseIndexForHour(hour)].name;
      return '每日 ${hour.toString().padLeft(2, '0')}:00（$ph）· '
          '${sumV > 0 ? '${formatTokens(sumV, empty: '0')} · $sumE 次' : '无记录'}';
    }
    if (phase != null) {
      final meta = _kPhases[phase];
      final sumV = _phaseSums[phase];
      final pct = _totalUsage > 0 ? (sumV / _totalUsage * 100).round() : 0;
      return '${meta.name} ${meta.range} · 占比 $pct% · '
          '${sumV > 0 ? formatTokens(sumV, empty: '0') : '无记录'}';
    }
    return '';
  }

  VoidCallback? _buildMobileDrillAction() {
    final f = _mobileSelected;
    if (f.day != null && f.hour != null) {
      if (widget.onSelectCell == null) return null;
      return () => widget.onSelectCell!(f.day!, f.hour!);
    }
    if (f.day != null) {
      if (widget.onSelectWeekday == null) return null;
      return () => widget.onSelectWeekday!(f.day!);
    }
    if (f.hour != null) {
      if (widget.onSelectHour == null) return null;
      return () => widget.onSelectHour!(f.hour!);
    }
    if (f.phase != null && widget.onSelectHour != null && _phaseSums[f.phase!] > 0) {
      final h = _phasePeakHours[f.phase!];
      return () => widget.onSelectHour!(h);
    }
    return null;
  }

  void _triggerDesktopTap(_RhythmFocus hit) {
    if (hit.day != null && hit.hour != null) {
      widget.onSelectCell?.call(hit.day!, hit.hour!);
    } else if (hit.day != null) {
      widget.onSelectWeekday?.call(hit.day!);
    } else if (hit.hour != null) {
      widget.onSelectHour?.call(hit.hour!);
    } else if (hit.phase != null && _phaseSums[hit.phase!] > 0) {
      widget.onSelectHour?.call(_phasePeakHours[hit.phase!]);
    }
  }

  void _handleMobileTap(_RhythmFocus hit) {
    if (!_hasFocus(hit)) return;
    if (_sameFocus(_mobileSelected, hit)) {
      _triggerDesktopTap(hit);
      return;
    }
    setState(() => _mobileSelected = hit);
  }

  Widget _buildHeaderTrailing(QingyaPalette c) {
    final hasData = _peakVal > 0 && _peakDay >= 0;
    final peakLabel = hasData
        ? '高峰 周${_dayNames[_peakDay]} ${_peakHour.toString().padLeft(2, '0')}:00'
        : '近 14 天';
    final domColor = _phaseColor(c, _dominantPhase);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (hasData) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(
              color: domColor.withValues(alpha: c.isDark ? 0.16 : 0.12),
              borderRadius: BorderRadius.circular(QingyaRadius.pill),
            ),
            child: Text(
              _kPhases[_dominantPhase].chronotype,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w500,
                color: domColor,
              ),
            ),
          ),
          const SizedBox(width: 8),
        ],
        Text(
          peakLabel,
          style: TextStyle(
            fontSize: 12,
            color: c.textTertiary,
            fontFeatures: kTabularFigures,
          ),
        ),
      ],
    );
  }

  Widget _buildDial({
    required QingyaPalette c,
    required double dialSize,
    required bool desktop,
  }) {
    final canvasWidget = GestureDetector(
      key: const ValueKey('rhythm_circadian_dial'),
      behavior: HitTestBehavior.opaque,
      onTapUp: (details) {
        final metrics = _DialMetrics.compute(Size.square(dialSize));
        final hit = metrics.hitTest(details.localPosition);
        if (!_hasFocus(hit)) return;
        if (desktop) {
          _triggerDesktopTap(hit);
        } else {
          _handleMobileTap(hit);
        }
      },
      child: RepaintBoundary(
        child: CustomPaint(
          size: Size.square(dialSize),
          painter: _CircadianDialPainter(
            palette: c,
            usageGrid: _usageGrid,
            daySums: _daySums,
            phaseSums: _phaseSums,
            totalUsage: _totalUsage,
            peakVal: _peakVal,
            peakDay: _peakDay,
            peakHour: _peakHour,
            hover: _hover,
            selected: desktop ? _kEmptyFocus : _mobileSelected,
          ),
        ),
      ),
    );

    if (!desktop) return canvasWidget;

    final clickable = widget.onSelectCell != null || widget.onSelectHour != null;
    return MouseRegion(
      cursor: clickable ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onHover: (event) {
        if (UiInteractionGate.instance.isBusy) return;
        final metrics = _DialMetrics.compute(Size.square(dialSize));
        _setHover(metrics.hitTest(event.localPosition));
      },
      onExit: (_) => _setHover(_kEmptyFocus),
      child: canvasWidget,
    );
  }

  Widget _buildPhaseItem(
    QingyaPalette c,
    int phaseIdx, {
    required bool desktop,
    required bool compact,
    required _RhythmFocus activeFocus,
  }) {
    final meta = _kPhases[phaseIdx];
    final color = _phaseColor(c, phaseIdx);
    final sum = _phaseSums[phaseIdx];
    final ratio = _totalUsage > 0 ? (sum / _totalUsage).clamp(0.0, 1.0) : 0.0;
    final pct = (ratio * 100).round();

    final isFocused = activeFocus.phase == phaseIdx ||
        (activeFocus.hour != null &&
            _phaseIndexForHour(activeFocus.hour!) == phaseIdx);
    final isDimmed = activeFocus.phase != null && activeFocus.phase != phaseIdx;

    final content = Opacity(
      opacity: isDimmed ? 0.36 : 1.0,
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: compact ? 7 : 6,
          vertical: compact ? 6 : 3.5,
        ),
        decoration: BoxDecoration(
          color: isFocused
              ? c.surfaceSubtle
              : (compact ? c.surfaceSubtle.withValues(alpha: 0.55) : Colors.transparent),
          borderRadius: BorderRadius.circular(QingyaRadius.xs + 2),
          border: compact && isFocused
              ? Border.all(color: color.withValues(alpha: 0.55), width: 1)
              : null,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Container(
                  width: compact ? 6 : 7,
                  height: compact ? 6 : 7,
                  decoration: BoxDecoration(
                    color: color,
                    shape: BoxShape.circle,
                  ),
                ),
                SizedBox(width: compact ? 4.5 : 6),
                Text(
                  meta.name,
                  style: TextStyle(
                    fontSize: compact ? 11 : 11.5,
                    fontWeight: isFocused ? FontWeight.w600 : FontWeight.w500,
                    color: isFocused ? c.textPrimary : c.textSecondary,
                  ),
                ),
                SizedBox(width: compact ? 3.5 : 5),
                Expanded(
                  child: Text(
                    meta.range,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: qingyaMonoStyle(
                      size: compact ? 9.5 : 10,
                      color: c.textTertiary,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Text(
                  '$pct%',
                  style: qingyaMonoStyle(
                    size: compact ? 10.5 : 11,
                    weight: FontWeight.w600,
                    color: sum > 0 ? c.textPrimary : c.textTertiary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            ClipRRect(
              borderRadius: BorderRadius.circular(QingyaRadius.pill),
              child: SizedBox(
                height: 3.5,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ColoredBox(color: c.circadianTrack),
                    FractionallySizedBox(
                      alignment: Alignment.centerLeft,
                      widthFactor: ratio,
                      child: ColoredBox(color: color),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );

    final focusTarget = (day: null, hour: null, phase: phaseIdx);
    final tappable = GestureDetector(
      key: ValueKey('rhythm_phase_$phaseIdx'),
      behavior: HitTestBehavior.opaque,
      onTap: () => desktop
          ? _triggerDesktopTap(focusTarget)
          : _handleMobileTap(focusTarget),
      child: content,
    );

    if (!desktop) return tappable;

    return MouseRegion(
      cursor: widget.onSelectHour != null && sum > 0
          ? SystemMouseCursors.click
          : SystemMouseCursors.basic,
      onEnter: (_) {
        if (!UiInteractionGate.instance.isBusy) _setHover(focusTarget);
      },
      onExit: (_) => _setHover(_kEmptyFocus),
      child: tappable,
    );
  }

  Widget _buildWeekdayStrip(
    QingyaPalette c, {
    required bool desktop,
    required _RhythmFocus activeFocus,
  }) {
    final maxDaySum = _daySums.fold<int>(0, math.max);

    return Row(
      children: [
        for (var d = 0; d < 7; d++) ...[
          if (d == 5)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 3),
              child: Container(
                width: 1,
                height: 12,
                color: c.divider,
              ),
            )
          else if (d > 0)
            const SizedBox(width: 3),
          Expanded(
            child: _buildWeekdayChip(
              c,
              dayIdx: d,
              desktop: desktop,
              selected: activeFocus.day == d && activeFocus.hour == null,
              ratio: maxDaySum > 0 ? (_daySums[d] / maxDaySum).clamp(0.0, 1.0) : 0.0,
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildWeekdayChip(
    QingyaPalette c, {
    required int dayIdx,
    required bool desktop,
    required bool selected,
    required double ratio,
  }) {
    final focusTarget = (day: dayIdx, hour: null, phase: null);
    final accent = dayIdx >= 5 ? c.circadianEvening : c.circadianMorning;

    final chip = Container(
      height: desktop ? 24 : 30,
      decoration: BoxDecoration(
        color: selected ? c.surfaceSubtle : Colors.transparent,
        borderRadius: BorderRadius.circular(QingyaRadius.xs + 1),
        border: Border.all(
          color: selected ? accent.withValues(alpha: 0.7) : c.hairline.withValues(alpha: 0.65),
          width: selected ? 1.1 : 0.8,
        ),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            _dayNames[dayIdx],
            style: TextStyle(
              fontSize: desktop ? 10.5 : 11.5,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              color: selected
                  ? c.textPrimary
                  : (dayIdx >= 5 ? c.textTertiary : c.textSecondary),
              height: 1.1,
            ),
          ),
          const SizedBox(height: 2.5),
          Container(
            width: 12,
            height: 2,
            decoration: BoxDecoration(
              color: ratio > 0
                  ? accent.withValues(alpha: 0.25 + 0.75 * ratio)
                  : c.circadianTrack,
              borderRadius: BorderRadius.circular(QingyaRadius.pill),
            ),
          ),
        ],
      ),
    );

    final tappable = GestureDetector(
      key: ValueKey('rhythm_weekday_$dayIdx'),
      behavior: HitTestBehavior.opaque,
      onTap: () => desktop
          ? _triggerDesktopTap(focusTarget)
          : _handleMobileTap(focusTarget),
      child: chip,
    );

    if (!desktop) return tappable;

    return MouseRegion(
      cursor: widget.onSelectWeekday != null
          ? SystemMouseCursors.click
          : SystemMouseCursors.basic,
      onEnter: (_) {
        if (!UiInteractionGate.instance.isBusy) _setHover(focusTarget);
      },
      onExit: (_) => _setHover(_kEmptyFocus),
      child: tappable,
    );
  }

  @override
  Widget build(BuildContext context) {
    _rebuildGrid();
    final c = context.qingya;
    final desktop = widget.isDesktop ?? isWideLayout(context);

    final workdayPct = _totalUsage > 0
        ? (_workdayUsage / _totalUsage * 100).round()
        : 0;
    final weekendPct = _totalUsage > 0 ? (100 - workdayPct) : 0;

    final hasMobileSelection = !desktop && _hasFocus(_mobileSelected);
    final mobileSummary =
        hasMobileSelection ? _summaryFor(_mobileSelected) : '';
    final mobileDrillAction =
        hasMobileSelection ? _buildMobileDrillAction() : null;

    final mainBody = LayoutBuilder(
      builder: (context, constraints) {
        final sideBySide = desktop && constraints.maxWidth >= 380;

        if (sideBySide) {
          final maxH = constraints.maxHeight.isFinite
              ? constraints.maxHeight
              : 210.0;
          final dialSize = math
              .min(maxH, constraints.maxWidth * 0.48)
              .clamp(144.0, 232.0);

          return ValueListenableBuilder<_RhythmFocus>(
            valueListenable: _hover,
            builder: (_, focus, __) {
              return Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  SizedBox(
                    width: dialSize,
                    height: dialSize,
                    child: _buildDial(
                      c: c,
                      dialSize: dialSize,
                      desktop: true,
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var p = 0; p < 4; p++) ...[
                          if (p > 0) const SizedBox(height: 5),
                          _buildPhaseItem(
                            c,
                            p,
                            desktop: true,
                            compact: false,
                            activeFocus: focus,
                          ),
                        ],
                        const SizedBox(height: 7),
                        Divider(height: 1, color: c.divider),
                        const SizedBox(height: 7),
                        _buildWeekdayStrip(
                          c,
                          desktop: true,
                          activeFocus: focus,
                        ),
                      ],
                    ),
                  ),
                ],
              );
            },
          );
        }

        // 窄屏 / 移动端：居中星盘 + 7 日快捷条 + 2×2 四时段概览，无需横向滚动。
        final dialSize = (constraints.maxWidth * 0.62).clamp(176.0, 224.0);
        final activeFocus = desktop ? _hover.value : _mobileSelected;

        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: _buildDial(
                c: c,
                dialSize: dialSize,
                desktop: desktop,
              ),
            ),
            const SizedBox(height: 10),
            _buildWeekdayStrip(
              c,
              desktop: desktop,
              activeFocus: activeFocus,
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: _buildPhaseItem(
                    c,
                    0,
                    desktop: desktop,
                    compact: true,
                    activeFocus: activeFocus,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _buildPhaseItem(
                    c,
                    1,
                    desktop: desktop,
                    compact: true,
                    activeFocus: activeFocus,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: _buildPhaseItem(
                    c,
                    2,
                    desktop: desktop,
                    compact: true,
                    activeFocus: activeFocus,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _buildPhaseItem(
                    c,
                    3,
                    desktop: desktop,
                    compact: true,
                    activeFocus: activeFocus,
                  ),
                ),
              ],
            ),
          ],
        );
      },
    );

    return DashboardCard(
      title: '工作节律',
      expandChild: widget.expandHeight,
      trailing: _buildHeaderTrailing(c),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.expandHeight) Expanded(child: mainBody) else mainBody,
          if (hasMobileSelection) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      mobileSummary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        color: c.textPrimary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ),
                  if (mobileDrillAction != null) ...[
                    const SizedBox(width: 8),
                    TextButton(
                      onPressed: mobileDrillAction,
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: const Text('查看详情 ›'),
                    ),
                  ],
                ],
              ),
            ),
          ],
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: desktop
                    ? ValueListenableBuilder<_RhythmFocus>(
                        valueListenable: _hover,
                        builder: (_, focus, __) {
                          final active = _hasFocus(focus);
                          final text = active
                              ? _summaryFor(focus)
                              : '外周一 → 内周日 · 悬停星盘或时段下钻';
                          return Text(
                            text,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: active ? c.textPrimary : c.textTertiary,
                              fontFeatures: kTabularFigures,
                            ),
                          );
                        },
                      )
                    : Text(
                        '点选星盘或星期预览 · 再次点击下钻',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: c.textTertiary,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
              ),
              const SizedBox(width: 8),
              Text(
                _totalUsage > 0
                    ? '工作日 $workdayPct% · 周末 $weekendPct%'
                    : '近 14 天',
                style: qingyaMonoStyle(
                  size: 11,
                  color: c.textTertiary,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 昼夜星盘统一极坐标几何模型（绘制与点击/悬停反算共用同一套半径与角度公式）。
class _DialMetrics {
  const _DialMetrics({
    required this.center,
    required this.dialR,
    required this.outerEdge,
    required this.innerEdge,
    required this.wkndExtraGap,
    required this.ringStep,
    required this.ringThick,
  });

  final Offset center;
  final double dialR;
  final double outerEdge;
  final double innerEdge;
  final double wkndExtraGap;
  final double ringStep;
  final double ringThick;

  static _DialMetrics compute(Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    const outerLabelPad = 18.0;
    final dialR =
        (math.min(size.width, size.height) / 2 - outerLabelPad).clamp(44.0, 140.0);
    final outerEdge = dialR - 4.0;
    final innerEdge = dialR * 0.43;
    final wkndExtraGap = (outerEdge - innerEdge) * 0.085;
    final ringStep = (outerEdge - innerEdge - wkndExtraGap) / 7.0;
    final ringThick = (ringStep * 0.74).clamp(2.4, 9.0);
    return _DialMetrics(
      center: center,
      dialR: dialR,
      outerEdge: outerEdge,
      innerEdge: innerEdge,
      wkndExtraGap: wkndExtraGap,
      ringStep: ringStep,
      ringThick: ringThick,
    );
  }

  /// d = 0（周一）位于最外环，d = 6（周日）位于最内环。
  double ringRadius(int d) {
    final extra = d >= 5 ? wkndExtraGap : 0.0;
    return outerEdge - d * ringStep - extra - ringStep * 0.5;
  }

  /// 00 点位于底部 (+π/2)，06 点在左 (π)，12 点在顶 (-π/2)，18 点在右 (0)。
  double hourAngle(int h) => (h / 24.0) * 2 * math.pi + math.pi / 2;

  _RhythmFocus hitTest(Offset pos) {
    final dx = pos.dx - center.dx;
    final dy = pos.dy - center.dy;
    final dist = math.sqrt(dx * dx + dy * dy);
    if (dist < innerEdge - 3 || dist > dialR + 16) return _kEmptyFocus;

    final raw = math.atan2(dy, dx) - math.pi / 2;
    final norm = (raw % (2 * math.pi) + 2 * math.pi) % (2 * math.pi);
    final h = ((norm / (2 * math.pi)) * 24.0).round() % 24;

    if (dist <= outerEdge + 3) {
      var bestD = 0;
      var bestDelta = double.infinity;
      for (var d = 0; d < 7; d++) {
        final delta = (dist - ringRadius(d)).abs();
        if (delta < bestDelta) {
          bestDelta = delta;
          bestD = d;
        }
      }
      return (day: bestD, hour: h, phase: null);
    }

    // 落在外圈时刻刻度带上时命中整小时列。
    return (day: null, hour: h, phase: null);
  }
}

class _CircadianDialPainter extends CustomPainter {
  _CircadianDialPainter({
    required this.palette,
    required this.usageGrid,
    required this.daySums,
    required this.phaseSums,
    required this.totalUsage,
    required this.peakVal,
    required this.peakDay,
    required this.peakHour,
    required this.hover,
    required this.selected,
  }) : super(repaint: hover);

  static const _dayNames = ['一', '二', '三', '四', '五', '六', '日'];

  final QingyaPalette palette;
  final List<List<int>> usageGrid;
  final List<int> daySums;
  final List<int> phaseSums;
  final int totalUsage;
  final int peakVal;
  final int peakDay;
  final int peakHour;
  final ValueNotifier<_RhythmFocus> hover;
  final _RhythmFocus selected;

  _RhythmFocus get _activeFocus {
    final h = hover.value;
    if (h.day != null || h.hour != null || h.phase != null) return h;
    return selected;
  }

  bool _matchesFocus(_RhythmFocus f, int d, int h) {
    if (f.day != null && f.hour != null) return f.day == d && f.hour == h;
    if (f.day != null) return f.day == d;
    if (f.hour != null) return f.hour == h;
    if (f.phase != null) return _phaseIndexForHour(h) == f.phase;
    return false;
  }

  void _paintCenteredText(
    Canvas canvas,
    String text,
    Offset center,
    TextStyle style, {
    double maxWidth = 90,
  }) {
    final tp = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: maxWidth);
    tp.paint(canvas, Offset(center.dx - tp.width / 2, center.dy - tp.height / 2));
  }

  @override
  void paint(Canvas canvas, Size size) {
    final m = _DialMetrics.compute(size);
    final focus = _activeFocus;
    final hasFocus =
        focus.day != null || focus.hour != null || focus.phase != null;
    const arcStep = (2 * math.pi) / 24.0;
    const padAngle = 0.036;

    // 1. 外圈基准圆与 24 小时刻度
    canvas.drawCircle(
      m.center,
      m.dialR,
      Paint()
        ..color = palette.divider
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.9,
    );
    final tickPaint = Paint()..style = PaintingStyle.stroke;
    for (var h = 0; h < 24; h++) {
      final a = m.hourAngle(h);
      final major = h % 6 == 0;
      final highlightedHour = focus.hour == h;
      final r1 = m.dialR;
      final r2 = m.dialR + (major ? 4.8 : 2.6);
      tickPaint
        ..color = highlightedHour
            ? _phaseColor(palette, _phaseIndexForHour(h))
            : palette.textTertiary.withValues(alpha: major ? 0.78 : 0.30)
        ..strokeWidth = highlightedHour ? 1.8 : (major ? 1.2 : 0.8);
      canvas.drawLine(
        Offset(m.center.dx + r1 * math.cos(a), m.center.dy + r1 * math.sin(a)),
        Offset(m.center.dx + r2 * math.cos(a), m.center.dy + r2 * math.sin(a)),
        tickPaint,
      );
    }

    // 2. 四方位时刻标（12 午在顶、18 在右、00 夜在底、06 在左）
    final cardinalStyle = qingyaMonoStyle(
      size: 9.0,
      color: palette.textTertiary,
    );
    _paintCenteredText(
      canvas,
      '12 午',
      Offset(m.center.dx, m.center.dy - m.dialR - 11.5),
      cardinalStyle,
    );
    _paintCenteredText(
      canvas,
      '00 夜',
      Offset(m.center.dx, m.center.dy + m.dialR + 11.5),
      cardinalStyle,
    );
    _paintCenteredText(
      canvas,
      '06',
      Offset(m.center.dx - m.dialR - 11.5, m.center.dy),
      cardinalStyle,
    );
    _paintCenteredText(
      canvas,
      '18',
      Offset(m.center.dx + m.dialR + 11.5, m.center.dy),
      cardinalStyle,
    );

    // 3. 工作日（外 5 环）与周末（内 2 环）之间的轻虚线分隔环
    final sepR = m.ringRadius(4) - m.ringStep * 0.5 - m.wkndExtraGap * 0.5;
    final sepPaint = Paint()
      ..color = palette.divider
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.8;
    const dashCount = 48;
    const dashSweep = (2 * math.pi / dashCount) * 0.48;
    final sepRect = Rect.fromCircle(center: m.center, radius: sepR);
    for (var i = 0; i < dashCount; i++) {
      canvas.drawArc(
        sepRect,
        i * (2 * math.pi / dashCount),
        dashSweep,
        false,
        sepPaint,
      );
    }

    // 4. 七道同心底轨
    final trackPaint = Paint()
      ..color = palette.circadianTrack
      ..style = PaintingStyle.stroke
      ..strokeWidth = (m.ringThick * 0.72).clamp(1.8, 7.0);
    for (var d = 0; d < 7; d++) {
      final isFocusDay = focus.day == d && focus.hour == null;
      trackPaint.color = isFocusDay
          ? palette.textTertiary.withValues(alpha: 0.28)
          : palette.circadianTrack;
      canvas.drawCircle(m.center, m.ringRadius(d), trackPaint);
    }

    // 5. 活跃小时弧段（四段昼夜光色 + 强度调制粗细与亮度）
    final arcPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    for (var d = 0; d < 7; d++) {
      final r = m.ringRadius(d);
      final rect = Rect.fromCircle(center: m.center, radius: r);
      for (var h = 0; h < 24; h++) {
        final v = usageGrid[d][h];
        final matched = hasFocus && _matchesFocus(focus, d, h);
        final a0 = m.hourAngle(h) - arcStep * 0.5 + padAngle;
        const sweep = arcStep - padAngle * 2;

        if (v <= 0 || peakVal <= 0) {
          // 悬停在空时段时仍给出细腻的弱光标弧反馈。
          if (matched && focus.day != null && focus.hour != null) {
            arcPaint
              ..color = palette.textSecondary.withValues(alpha: 0.55)
              ..strokeWidth = m.ringThick * 0.65;
            canvas.drawArc(rect, a0, sweep, false, arcPaint);
          }
          continue;
        }

        final norm = math.sqrt((v / peakVal).clamp(0.0, 1.0));
        final phaseColor = _phaseColor(palette, _phaseIndexForHour(h));
        var alpha = 0.28 + 0.72 * norm;
        var sw = m.ringThick * (0.48 + 0.52 * norm);

        if (hasFocus) {
          if (matched) {
            alpha = 1.0;
            sw = (sw * 1.18).clamp(m.ringThick * 0.72, m.ringThick * 1.25);
          } else {
            alpha *= (focus.phase != null ? 0.22 : 0.30);
          }
        }

        arcPaint
          ..color = phaseColor.withValues(alpha: alpha.clamp(0.08, 1.0))
          ..strokeWidth = sw;
        canvas.drawArc(rect, a0, sweep, false, arcPaint);

        if (matched && focus.day != null && focus.hour != null) {
          canvas.drawArc(
            rect,
            a0,
            sweep,
            false,
            Paint()
              ..color = palette.textPrimary.withValues(alpha: 0.85)
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1.15
              ..strokeCap = StrokeCap.round,
          );
        }
      }
    }

    // 6. 峰值光点标注
    if (peakVal > 0 && peakDay >= 0 && peakHour >= 0) {
      final pr = m.ringRadius(peakDay);
      final pa = m.hourAngle(peakHour);
      final pt = Offset(
        m.center.dx + pr * math.cos(pa),
        m.center.dy + pr * math.sin(pa),
      );
      final peakColor = _phaseColor(palette, _phaseIndexForHour(peakHour));
      canvas.drawCircle(pt, 2.8, Paint()..color = Colors.white);
      canvas.drawCircle(
        pt,
        2.8,
        Paint()
          ..color = peakColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.4,
      );
    }

    // 7. 盘心动态读数（悬停态优先，默认展示全周峰值）
    String topText;
    String subText;
    Color subColor;

    if (focus.day != null && focus.hour != null) {
      final d = focus.day!;
      final h = focus.hour!;
      final ph = _phaseIndexForHour(h);
      final v = usageGrid[d][h];
      topText = '周${_dayNames[d]} ${h.toString().padLeft(2, '0')}:00';
      subText = v > 0
          ? '${_kPhases[ph].name} · ${formatTokens(v, empty: '0')}'
          : '${_kPhases[ph].name} · 无记录';
      subColor = _phaseColor(palette, ph);
    } else if (focus.day != null) {
      final d = focus.day!;
      final v = daySums[d];
      topText = '每周${_dayNames[d]}';
      subText = v > 0 ? formatTokens(v, empty: '0') : '无记录';
      subColor = d >= 5 ? palette.circadianEvening : palette.circadianMorning;
    } else if (focus.hour != null) {
      final h = focus.hour!;
      final ph = _phaseIndexForHour(h);
      var sumV = 0;
      for (var d = 0; d < 7; d++) {
        sumV += usageGrid[d][h];
      }
      topText = '每日 ${h.toString().padLeft(2, '0')}:00';
      subText = sumV > 0 ? formatTokens(sumV, empty: '0') : '无记录';
      subColor = _phaseColor(palette, ph);
    } else if (focus.phase != null) {
      final p = focus.phase!;
      final pct = totalUsage > 0 ? (phaseSums[p] / totalUsage * 100).round() : 0;
      topText = '${_kPhases[p].name} ${_kPhases[p].range}';
      subText = '占比 $pct%';
      subColor = _phaseColor(palette, p);
    } else if (peakVal > 0 && peakDay >= 0 && peakHour >= 0) {
      final ph = _phaseIndexForHour(peakHour);
      topText =
          '周${_dayNames[peakDay]} ${peakHour.toString().padLeft(2, '0')}:00';
      subText = '峰值 · ${formatTokens(peakVal, empty: '0')}';
      subColor = _phaseColor(palette, ph);
    } else {
      topText = '近 14 天';
      subText = '暂无记录';
      subColor = palette.textTertiary;
    }

    final centerMaxW = (m.innerEdge * 1.72).clamp(52.0, 120.0);
    _paintCenteredText(
      canvas,
      topText,
      Offset(m.center.dx, m.center.dy - 6.5),
      qingyaMonoStyle(
        size: 10.8,
        weight: FontWeight.w600,
        color: palette.textPrimary,
      ),
      maxWidth: centerMaxW,
    );
    _paintCenteredText(
      canvas,
      subText,
      Offset(m.center.dx, m.center.dy + 8.5),
      TextStyle(
        fontSize: 9.5,
        fontWeight: FontWeight.w500,
        color: subColor,
        fontFeatures: kTabularFigures,
      ),
      maxWidth: centerMaxW,
    );
  }

  @override
  bool shouldRepaint(covariant _CircadianDialPainter oldDelegate) {
    return oldDelegate.palette != palette ||
        oldDelegate.peakVal != peakVal ||
        oldDelegate.peakDay != peakDay ||
        oldDelegate.peakHour != peakHour ||
        oldDelegate.totalUsage != totalUsage ||
        oldDelegate.selected != selected ||
        !identical(oldDelegate.usageGrid, usageGrid);
  }
}
