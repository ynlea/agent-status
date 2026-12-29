import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/prefs/active_connection.dart';
import '../../data/repo/mcp_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../data/repo/usage_events_repository.dart';
import '../../data/repo/usage_insight_repository.dart';
import '../../data/repo/usage_repository.dart';
import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/charts/activity_heatmap_card.dart';
import '../widgets/charts/movers_comparison_card.dart';
import '../widgets/charts/multi_dim_ranking_grid.dart';
import '../widgets/charts/rhythm_grid_card.dart';
import '../widgets/charts/token_composition_bar.dart';
import '../widgets/charts/usage_trend_chart.dart';
import '../widgets/common/auto_refresh_control.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/interactive_stat_tiles.dart';
import '../widgets/common/liquid_nav_bar.dart';
import '../widgets/common/skeleton.dart';
import '../widgets/common/smooth_scroll.dart';
import '../widgets/empty_state.dart';
import '../widgets/mcp/mcp_linkage_cards.dart';
import '../widgets/quota_section.dart';
import '../widgets/usage_insight/usage_insight_drawer.dart';
import 'quotas_page.dart';

/// 用量分析中心：
/// - 吸顶激活筛选条 + 4 格可联动核心指标卡（点选直驱主趋势图与多维排行）
/// - 五段词元解剖条 + 2×2 固定槽位多维排行矩阵（支持交叉筛选）
/// - 双热力视角（24 周日历 + 7×24 工作节律）+ 周期异动对比
class UsagePage extends ConsumerStatefulWidget {
  const UsagePage({super.key});

  @override
  ConsumerState<UsagePage> createState() => _UsagePageState();
}

class _UsagePageState extends ConsumerState<UsagePage> {
  final _scrollCtrl = QingyaScrollController();
  UsageTrendMetric _selectedMetric = UsageTrendMetric.tokens;
  UsageTrendMetric? _secondaryMetric = UsageTrendMetric.hitRate;
  UsageTrendStackDimension _stackDimension = UsageTrendStackDimension.agent;
  bool _trendStacked = false;

  void _selectStackDimension(UsageTrendStackDimension next) {
    if (next == _stackDimension) return;
    setState(() => _stackDimension = next);
    unawaited(
      ref
          .read(usageRepositoryProvider.notifier)
          .setActiveStackDimension(_trendStacked ? next : null),
    );
  }

  void _handleTrendStyleChanged(UsageTrendStyle style) {
    final stacked = style == UsageTrendStyle.stackedAgent ||
        style == UsageTrendStyle.stackedArea;
    if (stacked == _trendStacked) return;
    _trendStacked = stacked;
    unawaited(
      ref
          .read(usageRepositoryProvider.notifier)
          .setActiveStackDimension(stacked ? _stackDimension : null),
    );
  }

  void _selectPrimaryMetric(UsageTrendMetric next) {
    if (next == _selectedMetric) return;
    setState(() {
      if (_secondaryMetric == next) {
        _secondaryMetric = _selectedMetric;
      }
      _selectedMetric = next;
    });
  }

  void _toggleSecondaryMetric(UsageTrendMetric target) {
    if (target == _selectedMetric) return;
    setState(() {
      _secondaryMetric = _secondaryMetric == target ? null : target;
    });
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _apply(UsageQueryState next) async {
    await ref.read(usageRepositoryProvider.notifier).setQuery(next);
  }

  ({String text, int trend})? _pctDelta(num? curr, num? prev) {
    if (curr == null || prev == null || prev <= 0) return null;
    final pct = ((curr - prev) / prev * 100).round();
    if (pct == 0) return (text: '0%', trend: 0);
    return (text: '${pct > 0 ? '+' : ''}$pct%', trend: pct > 0 ? 1 : -1);
  }

  ({String text, int trend})? _ppDelta(double? curr, double? prev) {
    if (curr == null || prev == null) return null;
    final diff = (curr - prev) * 100;
    if (diff.abs() < 0.05) return (text: '0pp', trend: 0);
    return (
      text: '${diff > 0 ? '+' : ''}${diff.toStringAsFixed(1)}pp',
      trend: diff > 0 ? 1 : -1,
    );
  }

  void _openRecords(UsageQueryState q) {
    final mappedRange = switch (q.preset) {
      UsageRangePreset.today => UsageEventsRange.today,
      UsageRangePreset.day1 => UsageEventsRange.day1,
      UsageRangePreset.day7 => UsageEventsRange.day7,
      UsageRangePreset.day30 => UsageEventsRange.day30,
      UsageRangePreset.all => UsageEventsRange.all,
      UsageRangePreset.custom => UsageEventsRange.custom,
    };
    navigateToRequestRecords(
      context,
      ref,
      range: mappedRange,
      customFrom: q.customFrom,
      customTo: q.customTo,
      machineId: q.machineId ?? '',
      agent: q.agent ?? '',
    );
  }

  String _resolveMachineId(String key, List<Machine> machines) {
    for (final m in machines) {
      if (m.machineId == key || m.machineName == key) return m.machineId;
    }
    return key;
  }

  String _formatInsightTitle(String kind, String key, {String? moverDim}) {
    final dim = kind == 'mover' ? (moverDim ?? 'model') : kind;
    if (dim == 'agent') return agentDisplayName(key);
    if (dim == 'project') {
      final parts = key.split('\x1f');
      final rawPath = parts.length > 1 ? parts[1] : key;
      final segs = rawPath
          .replaceAll('\\', '/')
          .split('/')
          .where((e) => e.isNotEmpty)
          .toList();
      return segs.isEmpty ? rawPath : segs.last;
    }
    return key;
  }

  void _openInsight({
    required UsageInsightRequest request,
    required String title,
    required UsageQueryState q,
    required List<Machine> machines,
    bool filterActive = false,
    void Function(UsageInsightRequest req, UsageInsightData? data)?
        onTogglePageFilter,
  }) {
    unawaited(
      showUsageInsightDrawer(
        context,
        request: request,
        initialTitle: title,
        actions: UsageInsightActions(
          filterActive: filterActive,
          onTogglePageFilter: onTogglePageFilter,
          onOpenSessions: (req, data) => openSessionsForInsight(
            context,
            ref,
            req: req,
            pageQuery: q,
            machines: machines,
            data: data,
          ),
          onOpenRecords: (req, data) => openRecordsForInsight(
            context,
            ref,
            req: req,
            pageQuery: q,
            machines: machines,
            data: data,
          ),
        ),
      ),
    );
  }

  void _openEntityInsight(
    String kind,
    String key,
    UsageQueryState q,
    List<Machine> machines, {
    String? moverDim,
  }) {
    final (from, to) = q.window();
    final prevWin = kind == 'mover' ? q.previousWindow() : null;
    final dim = kind == 'mover' ? (moverDim ?? 'model') : kind;
    final currentAgent = (q.agent ?? '').trim().toLowerCase();
    final currentMachine = (q.machineId ?? '').trim();

    bool filterActive = false;
    void Function(UsageInsightRequest, UsageInsightData?)? onToggleFilter;

    if (dim == 'agent') {
      final target = key.trim().toLowerCase();
      filterActive = target == currentAgent && target.isNotEmpty;
      onToggleFilter = (_, __) {
        if (filterActive) {
          unawaited(_apply(q.copyWith(clearAgent: true)));
        } else {
          unawaited(_apply(q.copyWith(agent: target)));
        }
      };
    } else if (dim == 'machine') {
      final targetId = _resolveMachineId(key, machines);
      filterActive = targetId == currentMachine && targetId.isNotEmpty;
      onToggleFilter = (_, data) {
        final resolved = (data?.extra?.machineId.isNotEmpty == true)
            ? data!.extra!.machineId
            : targetId;
        if (resolved == currentMachine) {
          unawaited(_apply(q.copyWith(clearMachine: true)));
        } else {
          unawaited(_apply(q.copyWith(machineId: resolved)));
        }
      };
    }

    _openInsight(
      request: UsageInsightRequest(
        kind: kind,
        key: key,
        moverDim: moverDim,
        from: from,
        to: to,
        prevFrom: prevWin?.$1,
        prevTo: prevWin?.$2,
        machineId: dim == 'machine' ? null : q.machineId,
        agent: dim == 'agent' ? null : q.agent,
      ),
      title: _formatInsightTitle(kind, key, moverDim: moverDim),
      q: q,
      machines: machines,
      filterActive: filterActive,
      onTogglePageFilter: onToggleFilter,
    );
  }

  void _openDayInsight(DateTime day, UsageQueryState q, List<Machine> machines) {
    final label =
        '${day.year.toString().padLeft(4, '0')}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';
    _openInsight(
      request: UsageInsightRequest(
        kind: 'day',
        key: label,
        machineId: q.machineId,
        agent: q.agent,
      ),
      title: label,
      q: q,
      machines: machines,
      onTogglePageFilter: (req, _) {
        final parts = req.key.split('-');
        final d = (parts.length == 3)
            ? DateTime(
                int.tryParse(parts[0]) ?? day.year,
                int.tryParse(parts[1]) ?? day.month,
                int.tryParse(parts[2]) ?? day.day,
              )
            : day;
        unawaited(
          _apply(
            q.copyWith(
              preset: UsageRangePreset.custom,
              customFrom: DateTime(d.year, d.month, d.day),
              customTo: DateTime(d.year, d.month, d.day, 23, 59, 59),
            ),
          ),
        );
      },
    );
  }

  void _openRhythmInsight({
    required UsageQueryState q,
    required List<Machine> machines,
    int? weekday,
    int? hour,
  }) {
    const wdNames = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
    final now = DateTime.now();
    final title = switch ((weekday, hour)) {
      (final w?, final h?) =>
        '${wdNames[w.clamp(0, 6)]} ${h.toString().padLeft(2, '0')}:00',
      (final w?, null) => '每${wdNames[w.clamp(0, 6)]} 汇总',
      (null, final h?) => '每日 ${h.toString().padLeft(2, '0')}:00 汇总',
      _ => '工作节律汇总',
    };
    _openInsight(
      request: UsageInsightRequest(
        kind: 'rhythm',
        weekday: weekday,
        hour: hour,
        from: now.subtract(const Duration(days: 14)),
        to: now,
        machineId: q.machineId,
        agent: q.agent,
      ),
      title: title,
      q: q,
      machines: machines,
    );
  }

  Future<void> _pickCustom(UsageQueryState q) async {
    final now = DateTime.now();
    final from = await showDatePicker(
      context: context,
      initialDate: q.customFrom ?? now.subtract(const Duration(days: 7)),
      firstDate: DateTime(2024),
      lastDate: now,
      helpText: '选择开始日期',
    );
    if (from == null || !mounted) return;
    final to = await showDatePicker(
      context: context,
      initialDate: q.customTo ?? now,
      firstDate: from,
      lastDate: now,
      helpText: '选择结束日期',
    );
    if (to == null || !mounted) return;
    await _apply(
      q.copyWith(
        preset: UsageRangePreset.custom,
        customFrom: DateTime(from.year, from.month, from.day),
        customTo: DateTime(to.year, to.month, to.day, 23, 59, 59),
      ),
    );
  }

  Future<void> _showFilterSheet({
    required UsageQueryState q,
    required List<Machine> machines,
    required List<String> agentOptions,
    required String machineValue,
    required String agentValue,
  }) async {
    var selectedMachine = machineValue;
    var selectedAgent = agentValue;

    await showQingyaAdaptiveSheet<void>(
      context: context,
      desktopMaxWidth: 480,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            final c = ctx.qingya;
            return SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 22),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Text(
                        '筛选用量范围',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                      const Spacer(),
                      TextButton(
                        onPressed: () => setModalState(() {
                          selectedMachine = '';
                          selectedAgent = '';
                        }),
                        child: const Text('重置'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  OutlinedButton.icon(
                    onPressed: () {
                      Navigator.of(ctx).pop();
                      unawaited(_pickCustom(q));
                    },
                    icon: const Icon(Icons.date_range_rounded, size: 16),
                    label: Text(
                      q.preset == UsageRangePreset.custom
                          ? '已选自定义日期，点击修改'
                          : '选择自定义日期范围',
                    ),
                  ),
                  if (machines.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    Text(
                      '设备',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: c.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilterPill(
                          label: '全部设备',
                          selected: selectedMachine.isEmpty,
                          onTap: () =>
                              setModalState(() => selectedMachine = ''),
                        ),
                        for (final mac in machines)
                          FilterPill(
                            label: mac.machineName,
                            selected: selectedMachine == mac.machineId,
                            onTap: () => setModalState(
                              () => selectedMachine = mac.machineId,
                            ),
                          ),
                      ],
                    ),
                  ],
                  if (agentOptions.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    Text(
                      '渠道',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: c.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilterPill(
                          label: '全部渠道',
                          selected: selectedAgent.isEmpty,
                          onTap: () => setModalState(() => selectedAgent = ''),
                        ),
                        for (final ag in agentOptions)
                          FilterPill(
                            label: agentDisplayName(ag),
                            selected: selectedAgent == ag,
                            agent: ag,
                            dotColor: c.agentColor(ag),
                            onTap: () =>
                                setModalState(() => selectedAgent = ag),
                          ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 18),
                  FilledButton(
                    onPressed: () {
                      Navigator.of(ctx).pop();
                      unawaited(
                        _apply(
                          q.copyWith(
                            machineId: selectedMachine.isEmpty
                                ? null
                                : selectedMachine,
                            clearMachine: selectedMachine.isEmpty,
                            agent: selectedAgent.isEmpty ? null : selectedAgent,
                            clearAgent: selectedAgent.isEmpty,
                          ),
                        ),
                      );
                    },
                    child: const Text('应用'),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return ShellFreezeConsumer(builder: _buildContent);
  }

  Widget _buildContent(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final viewport = viewportOf(context);
    final wide = viewport.isWide;
    final expanded = viewport.isExpanded;
    final ultraWide = viewport.isUltraWide;
    final hPad = qingyaHorizontalPadding(context);

    final snap = ref.watch(usageRepositoryProvider);
    final connected = ref.watch(
      statusRepositoryProvider.select((s) => s.connected),
    );
    ref.watch(statusRepositoryProvider.select((s) => s.machineNamesSignature));
    final machines = ref.read(statusRepositoryProvider).machines;
    final q = snap.query;
    final m = snap.summary?.metrics;
    final machineIds = machines.map((e) => e.machineId).toSet();
    final machineValue =
        (q.machineId != null && machineIds.contains(q.machineId))
            ? q.machineId!
            : '';
    final agentOptions = buildUsageAgentOptions(snap.availableAgents, q.agent);
    final agentValue = (q.agent != null &&
            agentOptions.contains(q.agent!.trim().toLowerCase()))
        ? q.agent!.trim().toLowerCase()
        : '';

    final trendPoints = buildUsageTrendPoints(
      trend: snap.trend,
      agentTrend: snap.agentTrend,
      stackTrend: snap.stackTrendFor(_stackDimension),
      stackDimension: _stackDimension,
      byHour: q.trendByHour,
      bucketed: q.trendBucketed,
      slots: q.trendSlots(),
    );

    String? selectedMachineName;
    if (machineValue.isNotEmpty) {
      for (final mac in machines) {
        if (mac.machineId == machineValue) {
          selectedMachineName = mac.machineName;
          break;
        }
      }
      selectedMachineName ??= machineValue;
    }

    final activeFilterCount = [
      machineValue.isNotEmpty,
      agentValue.isNotEmpty,
      q.preset == UsageRangePreset.custom,
    ].where((e) => e).length;

    final rangeToggle = SegmentedToggle<UsageRangePreset>(
      compact: true,
      value: q.preset,
      options: const [
        (UsageRangePreset.today, '今天'),
        (UsageRangePreset.day1, '24h'),
        (UsageRangePreset.day7, '7天'),
        (UsageRangePreset.day30, '30天'),
        (UsageRangePreset.all, '全部'),
      ],
      onChanged: (p) => _apply(q.copyWith(preset: p)),
    );

    final filterChips = <ActiveFilterChipData>[
      if (machineValue.isNotEmpty && selectedMachineName != null)
        ActiveFilterChipData(
          dimension: '设备',
          label: selectedMachineName,
          onRemove: () => _apply(q.copyWith(clearMachine: true)),
        ),
      if (agentValue.isNotEmpty)
        ActiveFilterChipData(
          dimension: '渠道',
          label: agentDisplayName(agentValue),
          dotColor: c.agentColor(agentValue),
          onRemove: () => _apply(q.copyWith(clearAgent: true)),
        ),
      if (q.preset == UsageRangePreset.custom)
        ActiveFilterChipData(
          dimension: '日期',
          label: (q.customFrom != null && q.customTo != null)
              ? '${q.customFrom!.month}/${q.customFrom!.day} ~ ${q.customTo!.month}/${q.customTo!.day}'
              : '自定义日期',
          onRemove: () => _apply(q.copyWith(preset: UsageRangePreset.today)),
        ),
    ];

    List<Widget> buildSections() {
      if (snap.loading && m == null) {
        return const [QingyaUsageSkeleton()];
      }
      if (snap.error != null && m == null) {
        return [
          DashboardCard(
            child: EmptyState(
              icon: Icons.error_outline_rounded,
              title: '加载失败',
              subtitle: snap.error!,
            ),
          ),
        ];
      }
      if (m == null || m.eventCount == 0) {
        return [
          ActiveFilterStrip(
            chips: filterChips,
            onClearAll: () => _apply(
              q.copyWith(
                clearMachine: true,
                clearAgent: true,
                preset: q.preset == UsageRangePreset.custom
                    ? UsageRangePreset.today
                    : q.preset,
              ),
            ),
          ),
          const DashboardCard(
            child: EmptyState(
              icon: Icons.bar_chart_rounded,
              title: '这段时间暂无用量',
              subtitle: '试试切换其他时间范围或清除筛选条件',
            ),
          ),
        ];
      }

      final prev = snap.previousSummary?.metrics;
      final tokensDelta = _pctDelta(m.realUsage, prev?.realUsage);
      final costDelta = _pctDelta(m.estimatedCostUsd, prev?.estimatedCostUsd);
      final hitDelta = _ppDelta(m.cacheHitRate, prev?.cacheHitRate);
      final eventsDelta = _pctDelta(m.eventCount, prev?.eventCount);

      final hasSpark = trendPoints.length >= 2;
      final sparkLabels = hasSpark
          ? [for (final p in trendPoints) p.label]
          : const <String>[];
      List<double>? sparkFor(UsageTrendMetric metric) => hasSpark
          ? [for (final p in trendPoints) p.valueOf(metric)]
          : null;

      final statTiles = InteractiveStatTiles<UsageTrendMetric>(
        selectedId: _selectedMetric,
        secondaryId: _secondaryMetric,
        onSelect: _selectPrimaryMetric,
        onToggleSecondary: _toggleSecondaryMetric,
        tiles: [
          InteractiveStatTileData<UsageTrendMetric>(
            id: UsageTrendMetric.tokens,
            label: '总用量',
            value: formatTokens(m.realUsage, empty: '0'),
            deltaText: tokensDelta?.text,
            deltaTrend: tokensDelta?.trend ?? 0,
            accent: usageTrendMetricColor(c, UsageTrendMetric.tokens),
            subtext:
                '入 ${formatTokens(m.inputTokens, empty: '0')} · 出 ${formatTokens(m.outputTotal, empty: '0')}',
            sparkline: sparkFor(UsageTrendMetric.tokens),
            sparklineLabels: sparkLabels,
            sparklineFormatter: (v) =>
                formatUsageTrendValue(UsageTrendMetric.tokens, v),
          ),
          InteractiveStatTileData<UsageTrendMetric>(
            id: UsageTrendMetric.cost,
            label: '估算费用',
            value: formatUsd(m.estimatedCostUsd, priced: m.priced),
            deltaText: costDelta?.text,
            deltaTrend: costDelta?.trend ?? 0,
            accent: usageTrendMetricColor(c, UsageTrendMetric.cost),
            badge: m.priced ? null : '部分未定价',
            subtext: m.priced ? '按定价表估算' : '含未定价模型',
            sparkline: sparkFor(UsageTrendMetric.cost),
            sparklineLabels: sparkLabels,
            sparklineFormatter: (v) =>
                formatUsageTrendValue(UsageTrendMetric.cost, v),
          ),
          InteractiveStatTileData<UsageTrendMetric>(
            id: UsageTrendMetric.hitRate,
            label: '缓存命中',
            value: formatPercent(m.cacheHitRate),
            valueColor: c.cacheRateColor(m.cacheHitRate),
            deltaText: hitDelta?.text,
            deltaTrend: hitDelta?.trend ?? 0,
            accent: usageTrendMetricColor(c, UsageTrendMetric.hitRate),
            subtext: m.cacheSavedUsd != null && m.cacheSavedUsd! > 0
                ? '命中 ${formatTokens(m.cacheHitTokens, empty: '0')} · 省 ${formatCacheSavedUsd(m.cacheSavedUsd)}'
                : '命中 ${formatTokens(m.cacheHitTokens, empty: '0')}',
            sparkline: sparkFor(UsageTrendMetric.hitRate),
            sparklineLabels: sparkLabels,
            sparklineFormatter: (v) =>
                formatUsageTrendValue(UsageTrendMetric.hitRate, v),
          ),
          InteractiveStatTileData<UsageTrendMetric>(
            id: UsageTrendMetric.events,
            label: '调用次数',
            value: formatCompactInt(m.eventCount),
            deltaText: eventsDelta?.text,
            deltaTrend: eventsDelta?.trend ?? 0,
            accent: usageTrendMetricColor(c, UsageTrendMetric.events),
            subtext: m.eventCount > 0
                ? '均次 ${formatTokens((m.realUsage / m.eventCount).round(), empty: '0')}'
                : null,
            sparkline: sparkFor(UsageTrendMetric.events),
            sparklineLabels: sparkLabels,
            sparklineFormatter: (v) =>
                formatUsageTrendValue(UsageTrendMetric.events, v),
          ),
        ],
      );

      final ttftTooltipParts = <String>[
        if (m.p50TtftMs != null) 'P50 ${formatTtftMs(m.p50TtftMs)}',
        if (m.p90TtftMs != null) 'P90 ${formatTtftMs(m.p90TtftMs)}',
        if (m.ttftCount > 0) '${m.ttftCount} 次样本',
      ];
      final ttftAccent = m.avgTtftMs != null && m.avgTtftMs! > 0
          ? c.ttftColor(m.avgTtftMs)
          : usageTrendMetricColor(c, UsageTrendMetric.ttft);
      final tpsAccent = m.avgTps != null && m.avgTps! > 0
          ? c.tpsColor(m.avgTps)
          : usageTrendMetricColor(c, UsageTrendMetric.tps);
      final peakTpsAccent = m.peakTps != null && m.peakTps! > 0
          ? c.tpsColor(m.peakTps)
          : c.done;
      final performanceStrip = CompactPerfStrip(
        items: [
          CompactPerfItem(
            label: '平均首字',
            value: formatTtftMs(m.avgTtftMs),
            accent: ttftAccent,
            valueColor: c.ttftColor(m.avgTtftMs),
            active: _selectedMetric == UsageTrendMetric.ttft,
            secondary: _secondaryMetric == UsageTrendMetric.ttft,
            gaugeProgress: m.avgTtftMs != null && m.avgTtftMs! > 0
                ? (m.avgTtftMs! / 15000.0).clamp(0.06, 0.94)
                : null,
            gaugeReversed: false,
            hint: m.p50TtftMs != null ? 'P50 ${formatTtftMs(m.p50TtftMs)}' : null,
            tooltip: ttftTooltipParts.isEmpty
                ? '点击将首字延时叠加至右轴对比'
                : '${ttftTooltipParts.join(' · ')}（点击叠加/取消右轴对比）',
            onTap: () => _toggleSecondaryMetric(UsageTrendMetric.ttft),
          ),
          CompactPerfItem(
            label: '平均速度',
            value: formatTps(m.avgTps),
            accent: tpsAccent,
            valueColor: c.tpsColor(m.avgTps),
            active: _selectedMetric == UsageTrendMetric.tps,
            secondary: _secondaryMetric == UsageTrendMetric.tps,
            gaugeProgress: m.avgTps != null && m.avgTps! > 0
                ? (m.avgTps! / 200.0).clamp(0.06, 0.94)
                : null,
            gaugeReversed: true,
            tooltip: m.tpsCount > 0
                ? '${m.tpsCount} 次样本（点击叠加/取消右轴对比）'
                : '点击将生成速度叠加至右轴对比',
            onTap: () => _toggleSecondaryMetric(UsageTrendMetric.tps),
          ),
          CompactPerfItem(
            label: '峰值速度',
            value: formatTps(m.peakTps),
            accent: peakTpsAccent,
            valueColor: c.tpsColor(m.peakTps),
            gaugeProgress: m.peakTps != null && m.peakTps! > 0
                ? (m.peakTps! / 280.0).clamp(0.06, 0.94)
                : null,
            gaugeReversed: true,
            tooltip: m.peakTps != null && m.peakTps! > 0
                ? '持续流式峰值（点击叠加速度趋势）'
                : '暂无峰值样本',
            onTap: () => _toggleSecondaryMetric(UsageTrendMetric.tps),
          ),
          CompactPerfItem(
            label: '缓存节省',
            value: formatCacheSavedUsd(m.cacheSavedUsd),
            accent: c.done,
            gaugeProgress: m.cacheHitRate?.clamp(0.06, 0.94).toDouble(),
            gaugeReversed: true,
            hint: m.cacheHitTokens > 0
                ? '命中 ${formatTokens(m.cacheHitTokens, empty: '0')}'
                : null,
            tooltip: m.cacheHitTokens > 0
                ? '缓存命中 ${formatTokens(m.cacheHitTokens, empty: '0')}，估算节省费用'
                : '缓存命中节省费用',
          ),
        ],
      );

      final trendSubtitle = _secondaryMetric != null
          ? null
          : switch (_selectedMetric) {
              UsageTrendMetric.tps => '生成速度（tok/s）',
              UsageTrendMetric.ttft => '首字延时（TTFT）',
              _ => null,
            };
      final trendCard = UsageTrendChartCard(
        title: q.trendByHour ? '按小时趋势' : '消耗趋势',
        subtitle: trendSubtitle,
        points: trendPoints,
        height: ultraWide ? 360 : (expanded ? 292 : 228),
        metric: _selectedMetric,
        secondaryMetric: _secondaryMetric,
        showMetricTabs: false,
        showDualControls: true,
        enableStackDimensions: true,
        stackDimension: _stackDimension,
        stackLoading: snap.loadingStackDimension == _stackDimension,
        onStackDimensionChanged: _selectStackDimension,
        onStyleChanged: _handleTrendStyleChanged,
        onMetricChanged: _selectPrimaryMetric,
        onSecondaryMetricChanged: (next) =>
            setState(() => _secondaryMetric = next),
      );

      final anatomyCard = TokenAnatomyStripCard(metrics: m);

      final rankingGrid = MultiDimRankingGrid(
        metric: _selectedMetric,
        modelGroups: snap.modelBreakdown?.groups ?? const [],
        agentGroups: snap.agentBreakdown?.groups ?? const [],
        projectGroups: snap.projectBreakdown?.groups ?? const [],
        machineGroups: snap.machineBreakdown?.groups ?? const [],
        selectedAgent: agentValue.isEmpty ? null : agentValue,
        selectedMachineLabel: selectedMachineName,
        onTapModel: (g) => _openEntityInsight('model', g.key, q, machines),
        onTapProject: (g) => _openEntityInsight('project', g.key, q, machines),
        onTapAgent: (g) => _openEntityInsight('agent', g.key, q, machines),
        onTapMachine: (g) => _openEntityInsight('machine', g.key, q, machines),
      );

      final heatmapCard = ActivityHeatmapCard(
        data: snap.heatmap,
        isDesktop: wide,
        expandHeight: expanded,
        onSelectDay: (day, _) => _openDayInsight(day, q, machines),
      );

      final rhythmCard = RhythmGridCard(
        hourlyData: snap.rhythmHourly,
        isDesktop: wide,
        expandHeight: expanded,
        onSelectCell: (wd, hr) => _openRhythmInsight(
          q: q,
          machines: machines,
          weekday: wd,
          hour: hr,
        ),
        onSelectWeekday: (wd) => _openRhythmInsight(
          q: q,
          machines: machines,
          weekday: wd,
        ),
        onSelectHour: (hr) => _openRhythmInsight(
          q: q,
          machines: machines,
          hour: hr,
        ),
      );

      final moverGroup = const {'model', 'agent', 'project', 'machine'}
              .contains(q.groupBy)
          ? q.groupBy
          : 'model';
      final moverToggle = SegmentedToggle<String>(
        compact: true,
        value: moverGroup,
        options: const [
          ('model', '模型'),
          ('agent', '渠道'),
          ('project', '项目'),
          ('machine', '设备'),
        ],
        onChanged: (v) => _apply(q.copyWith(groupBy: v)),
      );

      MoversComparisonCard buildMoversCard({double? availableWidth}) =>
          MoversComparisonCard(
            current: snap.breakdown,
            previous: snap.previousBreakdown,
            groupBy: moverGroup,
            groupControl: moverToggle,
            availableWidth: availableWidth,
            onTapKey: (key) => _openEntityInsight(
              'mover',
              key,
              q,
              machines,
              moverDim: moverGroup,
            ),
          );

      final sectionGap = wide ? 18.0 : 14.0;
      final filterSig =
          '${q.preset.name}|${q.machineId ?? ''}|${q.agent ?? ''}|${q.customFrom?.millisecondsSinceEpoch ?? 0}|${q.customTo?.millisecondsSinceEpoch ?? 0}';
      return [
        QingyaDisconnectBanner(
          connected: connected,
          connection: ref.watch(activeConnectionProvider),
          onRetry: () => ref
              .read(usageRepositoryProvider.notifier)
              .refresh(forceNetwork: true),
        ),
        ActiveFilterStrip(
          chips: filterChips,
          onClearAll: () => _apply(
            q.copyWith(
              clearMachine: true,
              clearAgent: true,
              preset: q.preset == UsageRangePreset.custom
                  ? UsageRangePreset.today
                  : q.preset,
            ),
          ),
          trailingAction: TextButton(
            onPressed: () => _openRecords(q),
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: const Text('查看调用明细 ›', style: TextStyle(fontSize: 12)),
          ),
        ),
        QingyaEntrance(
          key: ValueKey('usage-sec-0-$filterSig'),
          index: 0,
          child: RepaintBoundary(child: statTiles),
        ),
        SizedBox(height: wide ? 10 : 8),
        QingyaEntrance(
          key: ValueKey('usage-sec-1-$filterSig'),
          index: 1,
          child: RepaintBoundary(child: performanceStrip),
        ),
        SizedBox(height: wide ? 16 : 12),
        QingyaEntrance(
          key: ValueKey('usage-sec-2-$filterSig'),
          index: 2,
          child: RepaintBoundary(child: trendCard),
        ),
        SizedBox(height: sectionGap),
        QingyaEntrance(
          key: ValueKey('usage-sec-3-$filterSig'),
          index: 3,
          child: RepaintBoundary(child: anatomyCard),
        ),
        SizedBox(height: sectionGap),
        QingyaEntrance(
          key: ValueKey('usage-sec-4-$filterSig'),
          index: 4,
          child: RepaintBoundary(child: rankingGrid),
        ),
        SizedBox(height: sectionGap),
        if (expanded)
          SizedBox(
            height: ultraWide ? 368 : 312,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: RepaintBoundary(child: heatmapCard)),
                SizedBox(width: ultraWide ? 20 : 18),
                Expanded(child: RepaintBoundary(child: rhythmCard)),
              ],
            ),
          )
        else ...[
          RepaintBoundary(child: heatmapCard),
          const SizedBox(height: 14),
          RepaintBoundary(child: rhythmCard),
        ],
        SizedBox(height: sectionGap),
        if (ultraWide)
          RepaintBoundary(
            child: _UsageBottomAnalyticsRow(
              query: q,
              moversCardBuilder: (availableWidth) =>
                  buildMoversCard(availableWidth: availableWidth),
            ),
          )
        else ...[
          RepaintBoundary(child: buildMoversCard()),
          SizedBox(height: sectionGap),
          RepaintBoundary(child: UsageMcpSummaryCard(query: q)),
        ],
      ];
    }

    final mobileQueryBar = Row(
      children: [
        Expanded(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: rangeToggle,
          ),
        ),
        const SizedBox(width: 8),
        QingyaHeaderIconButton(
          icon: Icons.filter_list_rounded,
          tooltip: '筛选',
          badgeDot: activeFilterCount > 0,
          badgeColor: c.primary,
          onTap: () => _showFilterSheet(
            q: q,
            machines: machines,
            agentOptions: agentOptions,
            machineValue: machineValue,
            agentValue: agentValue,
          ),
        ),
      ],
    );

    final sections = <Widget>[
      if (!wide) ...[
        mobileQueryBar,
        const SizedBox(height: 12),
      ],
      ...buildSections(),
    ];

    // 使用按需懒加载 ListView.builder，避免首屏一次性布局与绘制整页图表卡片。
    final scrollBody = ListView.builder(
      controller: _scrollCtrl,
      physics: qingyaScrollPhysics(alwaysScrollable: true),
      cacheExtent: 420,
      padding: EdgeInsets.fromLTRB(
        hPad,
        wide ? 16 : 12,
        hPad,
        wide ? 32 : kFloatingDockClearance,
      ),
      itemCount: sections.length,
      itemBuilder: (context, index) => Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: kQingyaFluidMaxWidth),
          child: SizedBox(
            width: double.infinity,
            child: sections[index],
          ),
        ),
      ),
    );

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: '用量',
            showMobileSettings: true,
            loading: wide && snap.loading,
            actions: [
              if (expanded) ...[
                rangeToggle,
                QingyaHeaderIconButton(
                  icon: Icons.filter_list_rounded,
                  tooltip: '筛选',
                  badgeDot: activeFilterCount > 0,
                  badgeColor: c.primary,
                  onTap: () => _showFilterSheet(
                    q: q,
                    machines: machines,
                    agentOptions: agentOptions,
                    machineValue: machineValue,
                    agentValue: agentValue,
                  ),
                ),
              ],
              if (!wide) const QuotaHeaderIconButton(),
              if (wide)
                QuotaHeaderPillButton(
                  onTap: () => unawaited(showQuotasModal(context)),
                ),
              if (wide)
                QingyaHeaderActionPill(
                  label: '记录',
                  icon: Icons.receipt_long_outlined,
                  onTap: () => _openRecords(q),
                )
              else
                QingyaHeaderIconButton(
                  icon: Icons.receipt_long_outlined,
                  tooltip: '调用记录',
                  onTap: () => _openRecords(q),
                ),
              if (wide && !expanded)
                QingyaHeaderIconButton(
                  icon: Icons.filter_list_rounded,
                  tooltip: '筛选',
                  badgeDot: activeFilterCount > 0,
                  badgeColor: c.primary,
                  onTap: () => _showFilterSheet(
                    q: q,
                    machines: machines,
                    agentOptions: agentOptions,
                    machineValue: machineValue,
                    agentValue: agentValue,
                  ),
                ),
              if (wide)
                QingyaAutoRefreshControl(
                  intervalProvider: usageAutoRefreshProvider,
                  pendingProvider: usageHasPendingUpdatesProvider,
                  loading: snap.loading,
                  onSelectInterval: (interval) => ref
                      .read(usageRepositoryProvider.notifier)
                      .setAutoRefresh(interval),
                  onRefresh: () {
                    unawaited(
                      ref
                          .read(usageRepositoryProvider.notifier)
                          .refresh(forceNetwork: true),
                    );
                  },
                ),
            ],
            bottom: (wide && !expanded)
                ? SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: rangeToggle,
                  )
                : null,
          ),
          Expanded(
            child: wide
                ? scrollBody
                : QingyaRefreshIndicator(
                    onRefresh: () => ref
                        .read(usageRepositoryProvider.notifier)
                        .refresh(forceNetwork: true),
                    child: scrollBody,
                  ),
          ),
        ],
      ),
    );
  }
}

/// 超宽屏底部分析区：有 MCP 工具调用数据时将「周期异动」与「网关工具调用分布」左右并排等高展示，
/// 无 MCP 数据时自动铺满「周期异动」不留空栏。
class _UsageBottomAnalyticsRow extends ConsumerWidget {
  const _UsageBottomAnalyticsRow({
    required this.query,
    required this.moversCardBuilder,
  });

  final UsageQueryState query;
  final Widget Function(double? availableWidth) moversCardBuilder;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (from, to) = query.window();
    final fromRounded =
        DateTime(from.year, from.month, from.day, from.hour, from.minute);
    final toRounded =
        DateTime(to.year, to.month, to.day, to.hour, to.minute);
    final data = ref
        .watch(
          usageMcpAnalyticsProvider(
            UsageMcpAnalyticsKey(
              fromIso: fromRounded.toUtc().toIso8601String(),
              toIso: toRounded.toUtc().toIso8601String(),
              machineId: query.machineId ?? '',
            ),
          ),
        )
        .valueOrNull;
    final hasMcpData = data != null && data.counts.all > 0;
    if (!hasMcpData) return moversCardBuilder(null);

    return LayoutBuilder(
      builder: (context, constraints) {
        const gap = 20.0;
        final leftCardWidth = (constraints.maxWidth - gap) * (7 / 12);
        // 扣除 DashboardCard 水平内边距（宽屏 18×2）与左右边框（1×2），保证与内部 LayoutBuilder 断点一致。
        final innerWidth = math.max(
          0.0,
          leftCardWidth - (isWideLayout(context) ? 38.0 : 34.0),
        );
        return IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(flex: 7, child: moversCardBuilder(innerWidth)),
              const SizedBox(width: gap),
              Expanded(flex: 5, child: UsageMcpSummaryCard(query: query)),
            ],
          ),
        );
      },
    );
  }
}
