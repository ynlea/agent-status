import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/repo/status_repository.dart';
import '../../data/repo/usage_events_repository.dart';
import '../../data/repo/usage_repository.dart';
import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/charts/token_composition_bar.dart';
import '../widgets/common/auto_refresh_control.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/model_icon.dart';
import '../widgets/common/skeleton.dart';
import '../widgets/common/smooth_scroll.dart';
import '../widgets/empty_state.dart';
import 'session_detail_page.dart';

/// 单次调用记录页：
/// - 统一毛玻璃吸顶顶栏（手机端带返回按钮，宽屏保留侧栏直达）
/// - 修正中等窗口表格挤压：>=1120 展示数据表，以下自动切换精致卡片
/// - 底层标识、路径与去重键统一收进详情页折叠区
class RequestRecordsPage extends ConsumerStatefulWidget {
  const RequestRecordsPage({
    super.key,
    this.managedByShell = false,
  });

  /// 桌面端挂载在 MainShell 分支 5 时，由 MainShell 统一按当前页签同步可见状态；
  /// 移动端作为独立顶层路由 `/mobile-records` 推入时由本页自行维护可见状态。
  final bool managedByShell;

  @override
  ConsumerState<RequestRecordsPage> createState() => _RequestRecordsPageState();
}

class _RequestRecordsPageState extends ConsumerState<RequestRecordsPage> {
  final _scrollCtrl = QingyaScrollController();
  final _searchCtrl = TextEditingController();
  Timer? _searchDebounce;
  late final UsageEventsRepository _eventsRepo;

  @override
  void initState() {
    super.initState();
    _eventsRepo = ref.read(usageEventsRepositoryProvider.notifier);
    _scrollCtrl.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (!widget.managedByShell) {
        _eventsRepo.setPageVisible(true);
      }
      _eventsRepo.setNearTop(true);
      final q = ref.read(usageEventsRepositoryProvider).query.query;
      if (q.isNotEmpty && _searchCtrl.text != q) {
        _searchCtrl.text = q;
      }
      unawaited(_eventsRepo.ensureLoaded());
    });
  }

  @override
  void dispose() {
    if (!widget.managedByShell) {
      _eventsRepo.setPageVisible(false);
    }
    _searchDebounce?.cancel();
    _scrollCtrl.removeListener(_onScroll);
    _scrollCtrl.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scrollCtrl.hasClients) return;
    final pos = _scrollCtrl.position;
    _eventsRepo.setNearTop(pos.pixels <= 120);
    if (pos.pixels >= pos.maxScrollExtent - 260) {
      unawaited(_eventsRepo.loadMore());
    }
  }

  Future<void> _apply(UsageEventsQueryState next) async {
    await ref.read(usageEventsRepositoryProvider.notifier).setQuery(next);
  }

  void _onSearchChanged(String raw) {
    setState(() {});
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 240), () {
      if (!mounted) return;
      final cur = ref.read(usageEventsRepositoryProvider).query;
      unawaited(_apply(cur.copyWith(query: raw)));
    });
  }

  Future<void> _pickCustomRange(UsageEventsQueryState q) async {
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
    final label =
        '${from.month.toString().padLeft(2, '0')}-${from.day.toString().padLeft(2, '0')}'
        ' ~ ${to.month.toString().padLeft(2, '0')}-${to.day.toString().padLeft(2, '0')}';
    await _apply(
      q.copyWith(
        range: UsageEventsRange.custom,
        customFrom: DateTime(from.year, from.month, from.day),
        customTo: DateTime(to.year, to.month, to.day, 23, 59, 59),
        customDateLabel: label,
      ),
    );
  }

  Future<void> _showFilterSheet({
    required UsageEventsQueryState q,
    required List<Machine> machines,
    required List<String> agentOptions,
    required List<String> modelOptions,
    required String machineValue,
    required String agentValue,
    required String modelValue,
  }) async {
    var selMachine = machineValue;
    var selAgent = agentValue;
    var selModel = modelValue;

    await showQingyaAdaptiveSheet<void>(
      context: context,
      desktopMaxWidth: 500,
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
                        '筛选调用记录',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                      const Spacer(),
                      TextButton(
                        onPressed: () => setModalState(() {
                          selMachine = '';
                          selAgent = '';
                          selModel = '';
                        }),
                        child: const Text('重置'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  OutlinedButton.icon(
                    onPressed: () {
                      Navigator.of(ctx).pop();
                      unawaited(_pickCustomRange(q));
                    },
                    icon: const Icon(Icons.date_range_rounded, size: 16),
                    label: Text(
                      q.range == UsageEventsRange.custom
                          ? '自定义日期：${q.customDateLabel ?? ''}'
                          : '选择自定义日期',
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
                          label: '全部',
                          selected: selMachine.isEmpty,
                          onTap: () => setModalState(() => selMachine = ''),
                        ),
                        for (final mac in machines)
                          FilterPill(
                            label: mac.machineName,
                            selected: selMachine == mac.machineId,
                            onTap: () =>
                                setModalState(() => selMachine = mac.machineId),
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
                          label: '全部',
                          selected: selAgent.isEmpty,
                          onTap: () => setModalState(() => selAgent = ''),
                        ),
                        for (final ag in agentOptions)
                          FilterPill(
                            label: agentDisplayName(ag),
                            selected: selAgent == ag,
                            agent: ag,
                            dotColor: c.agentColor(ag),
                            onTap: () => setModalState(() => selAgent = ag),
                          ),
                      ],
                    ),
                  ],
                  if (modelOptions.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    Text(
                      '模型',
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
                          label: '全部',
                          selected: selModel.isEmpty,
                          onTap: () => setModalState(() => selModel = ''),
                        ),
                        for (final m in modelOptions.take(18))
                          FilterPill(
                            label: m,
                            selected: selModel == m,
                            model: m,
                            onTap: () => setModalState(() => selModel = m),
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
                            machineId: selMachine,
                            agent: selAgent,
                            model: selModel,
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

  void _openRecordDetail(UsageEventItem item) {
    final wide = isWideLayout(context);
    final detail = _RequestRecordDetailView(
      item: item,
      embeddedDrawer: wide,
      onFilterMachine: (mid) {
        final cur = ref.read(usageEventsRepositoryProvider).query;
        unawaited(_apply(cur.copyWith(machineId: mid)));
      },
      onFilterAgent: (ag) {
        final cur = ref.read(usageEventsRepositoryProvider).query;
        unawaited(_apply(cur.copyWith(agent: ag)));
      },
      onFilterModel: (m) {
        final cur = ref.read(usageEventsRepositoryProvider).query;
        unawaited(_apply(cur.copyWith(model: m)));
      },
      onFilterSession: (sid, label) {
        final cur = ref.read(usageEventsRepositoryProvider).query;
        unawaited(_apply(cur.copyWith(sessionId: sid, sessionLabel: label)));
      },
    );

    if (wide) {
      unawaited(
        showQingyaDetailDrawer(
          context,
          title: item.model.isNotEmpty ? item.model : '调用详情',
          width: 560,
          child: detail,
        ),
      );
    } else {
      unawaited(
        showQingyaAdaptiveSheet<void>(
          context: context,
          mobileHeightFactor: 0.90,
          expandMobileHeight: true,
          builder: (_) => detail,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return ShellFreezeConsumer(builder: _buildContent);
  }

  Widget _buildContent(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final width = MediaQuery.sizeOf(context).width;
    final viewport = viewportOf(context);
    final wide = viewport.isWide;
    final expanded = viewport.isExpanded;
    final ultraWide = viewport.isUltraWide;

    ref.listen<String>(
      usageEventsRepositoryProvider.select((s) => s.query.query),
      (_, next) {
        if (_searchCtrl.text != next) {
          _searchCtrl.value = TextEditingValue(
            text: next,
            selection: TextSelection.collapsed(offset: next.length),
          );
        }
      },
    );

    final state = ref.watch(usageEventsRepositoryProvider);
    // 安全列宽断点：确保桌面数据表在动态列开启时依然舒展不挤压
    final showTtftCol = state.items.any((e) => e.ttftMs > 0);
    final showTpsCol = state.items.any((e) => e.tps != null && e.tps! > 0);
    final useTable = width >= ((showTtftCol && showTpsCol) ? 1240 : 1120);
    ref.watch(statusRepositoryProvider.select((s) => s.machineNamesSignature));
    final machines = ref.read(statusRepositoryProvider).machines;
    final wsConnected =
        ref.watch(statusRepositoryProvider.select((s) => s.connected));
    final usageAgents =
        ref.watch(usageRepositoryProvider.select((s) => s.availableAgents));
    final q = state.query;

    final machineIds = machines.map((m) => m.machineId).toSet();
    final machineValue = machineIds.contains(q.machineId) ? q.machineId : '';

    final agentOptions = buildUsageAgentOptions(
      [...state.availableAgents, ...usageAgents],
      q.agent,
    );
    final agentValue = agentOptions.contains(q.agent.trim().toLowerCase())
        ? q.agent.trim().toLowerCase()
        : '';

    final modelOptions = <String>[
      for (final m in state.availableModels)
        if (m.trim().isNotEmpty) m.trim(),
    ];
    if (q.model.isNotEmpty && !modelOptions.contains(q.model)) {
      modelOptions.insert(0, q.model);
    }
    final modelValue = modelOptions.contains(q.model) ? q.model : '';

    final extraFilterCount = [
      machineValue.isNotEmpty,
      agentValue.isNotEmpty,
      modelValue.isNotEmpty,
      q.range == UsageEventsRange.custom,
    ].where((e) => e).length;

    final rangeToggle = SegmentedToggle<UsageEventsRange>(
      compact: true,
      value: q.range,
      options: const [
        (UsageEventsRange.today, '今天'),
        (UsageEventsRange.day1, '24h'),
        (UsageEventsRange.day7, '7天'),
        (UsageEventsRange.day30, '30天'),
        (UsageEventsRange.all, '全部'),
      ],
      onChanged: (r) => _apply(q.copyWith(range: r, clearCustomDate: true)),
    );

    Widget buildMetricsStrip() {
      final sum = state.summary;
      if (sum == null) return const SizedBox.shrink();
      final ttftSub = (sum.p50TtftMs != null || sum.p90TtftMs != null)
          ? 'P50 ${formatTtftMs(sum.p50TtftMs)} · P90 ${formatTtftMs(sum.p90TtftMs)}'
          : (sum.ttftCount > 0 ? '${sum.ttftCount} 次样本' : null);
      final tpsSub = (sum.peakTps != null && sum.peakTps! > 0)
          ? '峰值 ${formatTps(sum.peakTps)}'
          : (sum.tpsCount > 0 ? '${sum.tpsCount} 次样本' : null);
      final cacheSub = (sum.cacheSavedUsd != null && sum.cacheSavedUsd! > 0)
          ? '命中 ${formatTokens(sum.cacheHitTokens, empty: '0')} · 省 ${formatCacheSavedUsd(sum.cacheSavedUsd)}'
          : formatTokens(sum.cacheHitTokens, empty: '0');

      final double? ttftGauge =
          wide && sum.avgTtftMs != null && sum.avgTtftMs! > 0
              ? (sum.avgTtftMs! / 5000.0).clamp(0.04, 1.0)
              : null;
      final double? avgTpsGauge = wide && sum.avgTps != null && sum.avgTps! > 0
          ? (sum.avgTps! / 200.0).clamp(0.04, 1.0)
          : null;
      final double? peakTpsGauge =
          wide && sum.peakTps != null && sum.peakTps! > 0
              ? (sum.peakTps! / 280.0).clamp(0.04, 1.0)
              : null;
      final double? cacheGauge =
          wide && sum.cacheHitRate != null && sum.cacheHitRate! > 0
              ? sum.cacheHitRate!.clamp(0.04, 1.0)
              : null;

      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MetricStrip(
            items: [
              MetricStripItem(
                label: '调用次数',
                value: formatCompactInt(sum.eventCount),
                accent: c.agentPi,
              ),
              MetricStripItem(
                label: '总用量',
                value: formatTokens(sum.realUsage, empty: '0'),
                accent: c.primary,
                subtext:
                    '入 ${formatTokens(sum.inputTokens, empty: '0')} · 出 ${formatTokens(sum.outputTotal, empty: '0')}',
              ),
              MetricStripItem(
                label: '估算费用',
                value: formatUsd(sum.estimatedCostUsd, priced: sum.priced),
                accent: c.agentClaude,
                badge: sum.priced ? null : '部分未定价',
              ),
              MetricStripItem(
                label: '缓存命中',
                value: formatPercent(sum.cacheHitRate),
                accent: c.done,
                progress: sum.cacheHitRate,
                subtext: cacheSub,
              ),
            ],
          ),
          const SizedBox(height: 8),
          CompactPerfStrip(
            items: [
              CompactPerfItem(
                label: '平均首字',
                value: formatTtftMs(sum.avgTtftMs),
                accent: c.ttftColor(sum.avgTtftMs),
                valueColor: c.ttftColor(sum.avgTtftMs),
                hint: sum.p50TtftMs != null
                    ? 'P50 ${formatTtftMs(sum.p50TtftMs)}'
                    : null,
                tooltip: ttftSub,
                gaugeProgress: ttftGauge,
              ),
              CompactPerfItem(
                label: '平均速度',
                value: formatTps(sum.avgTps),
                accent: c.tpsColor(sum.avgTps),
                valueColor: c.tpsColor(sum.avgTps),
                tooltip: tpsSub,
                gaugeProgress: avgTpsGauge,
                gaugeReversed: true,
              ),
              CompactPerfItem(
                label: '峰值速度',
                value: formatTps(sum.peakTps),
                accent: c.tpsColor(sum.peakTps),
                valueColor: c.tpsColor(sum.peakTps),
                tooltip: sum.peakTps != null && sum.peakTps! > 0
                    ? '持续流式峰值'
                    : null,
                gaugeProgress: peakTpsGauge,
                gaugeReversed: true,
              ),
              CompactPerfItem(
                label: '缓存节省',
                value: formatCacheSavedUsd(sum.cacheSavedUsd),
                accent: c.done,
                hint: sum.cacheHitTokens > 0
                    ? '命中 ${formatTokens(sum.cacheHitTokens, empty: '0')}'
                    : null,
                tooltip: sum.cacheHitTokens > 0
                    ? '命中 ${formatTokens(sum.cacheHitTokens, empty: '0')}'
                    : null,
                gaugeProgress: cacheGauge,
                gaugeReversed: true,
              ),
            ],
          ),
        ],
      );
    }

    final showCardCache = state.items.any((e) => e.cacheHitTokens > 0);
    final showCardContext = state.items.any((e) => e.totalContextTokens > 0);
    final showCardDuration = state.items.any((e) => e.durationMs > 0);
    final showCardSaved = state.items.any(
      (e) => e.cacheSavedUsd != null && e.cacheSavedUsd! > 0,
    );

    final hasAnyChip = q.sessionId.isNotEmpty ||
        machineValue.isNotEmpty ||
        agentValue.isNotEmpty ||
        modelValue.isNotEmpty ||
        q.hasCustomDate;

    final hPad = qingyaHorizontalPadding(context);
    final topPad = wide ? 16.0 : 12.0;

    final listContent = CustomScrollView(
      controller: _scrollCtrl,
      physics: qingyaScrollPhysics(alwaysScrollable: true),
      cacheExtent: kQingyaScrollCacheExtent,
      slivers: [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(hPad, topPad, hPad, 0),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!wide) ...[
                  Row(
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
                        badgeDot: extraFilterCount > 0,
                        badgeColor: c.primary,
                        onTap: () => _showFilterSheet(
                          q: q,
                          machines: machines,
                          agentOptions: agentOptions,
                          modelOptions: modelOptions,
                          machineValue: machineValue,
                          agentValue: agentValue,
                          modelValue: modelValue,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                ],
                Row(
                  children: [
                    Expanded(
                      child: SizedBox(
                        height: 38,
                        child: TextField(
                          controller: _searchCtrl,
                          onChanged: _onSearchChanged,
                          style: TextStyle(fontSize: 13, color: c.textPrimary),
                          decoration: InputDecoration(
                            hintText: '搜索模型、会话或设备',
                            hintStyle: TextStyle(
                              fontSize: 13,
                              color: c.textTertiary,
                            ),
                            filled: true,
                            fillColor: c.card,
                            prefixIcon: Icon(
                              Icons.search_rounded,
                              size: 17,
                              color: c.textTertiary,
                            ),
                            suffixIcon: _searchCtrl.text.isEmpty
                                ? null
                                : IconButton(
                                    onPressed: () {
                                      _searchCtrl.clear();
                                      setState(() {});
                                      unawaited(_apply(q.copyWith(query: '')));
                                    },
                                    icon: Icon(
                                      Icons.close_rounded,
                                      size: 15,
                                      color: c.textTertiary,
                                    ),
                                  ),
                            enabledBorder: OutlineInputBorder(
                              borderRadius:
                                  BorderRadius.circular(QingyaRadius.md),
                              borderSide: BorderSide(color: c.hairline),
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius:
                                  BorderRadius.circular(QingyaRadius.md),
                              borderSide: BorderSide(
                                color: c.primary.withValues(alpha: 0.72),
                                width: 1.2,
                              ),
                            ),
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                          ),
                        ),
                      ),
                    ),
                    if (wide &&
                        state.initialized &&
                        wsConnected &&
                        q.range != UsageEventsRange.custom) ...[
                      const SizedBox(width: 12),
                      Container(
                        height: 38,
                        padding: const EdgeInsets.symmetric(horizontal: 11),
                        decoration: BoxDecoration(
                          color: c.card,
                          borderRadius: BorderRadius.circular(QingyaRadius.md),
                          border: Border.all(color: c.hairline),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            QingyaBreathingDot(
                              color: c.done,
                              size: 6.5,
                              breathing: true,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              '实时同步',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                                color: c.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    if (q.activeFilterCount > 0 || q.hasCustomDate) ...[
                      const SizedBox(width: 8),
                      InkWell(
                        borderRadius: BorderRadius.circular(QingyaRadius.md),
                        onTap: () {
                          _searchCtrl.clear();
                          setState(() {});
                          unawaited(
                            ref
                                .read(usageEventsRepositoryProvider.notifier)
                                .resetFilters(),
                          );
                        },
                        child: Container(
                          height: 38,
                          padding: const EdgeInsets.symmetric(horizontal: 11),
                          decoration: BoxDecoration(
                            color: c.surfaceSubtle,
                            borderRadius:
                                BorderRadius.circular(QingyaRadius.md),
                            border: Border.all(color: c.hairline),
                          ),
                          alignment: Alignment.center,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.close_rounded,
                                size: 13.5,
                                color: c.textSecondary,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                '重置',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                  color: c.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                if (hasAnyChip) ...[
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 7,
                    runSpacing: 7,
                    children: [
                      if (q.sessionId.isNotEmpty)
                        _QingyaFilterPill(
                          label: q.sessionLabel.isNotEmpty
                              ? q.sessionLabel
                              : q.sessionId,
                          onRemove: () => _apply(q.copyWith(clearSession: true)),
                        ),
                      if (machineValue.isNotEmpty)
                        _QingyaFilterPill(
                          label: machines
                              .firstWhere((e) => e.machineId == machineValue)
                              .machineName,
                          onRemove: () => _apply(q.copyWith(machineId: '')),
                        ),
                      if (agentValue.isNotEmpty)
                        _QingyaFilterPill(
                          label: agentDisplayName(agentValue),
                          onRemove: () => _apply(q.copyWith(agent: '')),
                        ),
                      if (modelValue.isNotEmpty)
                        _QingyaFilterPill(
                          label: modelValue,
                          onRemove: () => _apply(q.copyWith(model: '')),
                        ),
                      if (q.hasCustomDate)
                        _QingyaFilterPill(
                          label: q.customDateLabel ?? '自定义日期',
                          onRemove: () => _apply(
                            q.copyWith(
                              range: UsageEventsRange.day1,
                              clearCustomDate: true,
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
                if (!wide && state.initialized) ...[
                  const SizedBox(height: 10),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 2),
                    child: Row(
                      children: [
                        Text(
                          '共 ${formatCompactInt(state.total)} 条记录',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                            fontFeatures: kTabularFigures,
                            color: c.textTertiary,
                          ),
                        ),
                        if (wsConnected &&
                            q.range != UsageEventsRange.custom) ...[
                          const SizedBox(width: 8),
                          QingyaBreathingDot(
                            color: c.done,
                            size: 6,
                            breathing: true,
                          ),
                          const SizedBox(width: 5),
                          Text(
                            '实时同步',
                            style: TextStyle(
                              fontSize: 12,
                              color: c.textTertiary,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
                if (state.summary != null) ...[
                  const SizedBox(height: 14),
                  buildMetricsStrip(),
                ],
                Consumer(
                  builder: (_, pendingRef, __) {
                    final pending =
                        pendingRef.watch(recordsPendingNewCountProvider);
                    if (pending <= 0) return const SizedBox.shrink();
                    return Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Center(
                        child: ActionChip(
                          avatar: Icon(
                            Icons.arrow_upward_rounded,
                            size: 14,
                            color: c.primary,
                          ),
                          label: Text(
                            '$pending 条新记录，点击刷新',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: c.primary,
                            ),
                          ),
                          onPressed: () {
                            if (_scrollCtrl.hasClients) {
                              unawaited(
                                _scrollCtrl.animateTo(
                                  0,
                                  duration: const Duration(milliseconds: 220),
                                  curve: Curves.easeOut,
                                ),
                              );
                            }
                            _eventsRepo.setNearTop(true);
                            unawaited(_eventsRepo.refresh());
                          },
                        ),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 14),
              ],
            ),
          ),
        ),
        if (state.loading && state.items.isEmpty)
          SliverPadding(
            padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 36),
            sliver: SliverToBoxAdapter(
              child: QingyaListSkeleton(
                itemCount: 5,
                showMetricsStrip: state.summary == null,
              ),
            ),
          )
        else if (state.error != null && state.items.isEmpty)
          SliverPadding(
            padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 36),
            sliver: SliverToBoxAdapter(
              child: DashboardCard(
                child: EmptyState(
                  icon: Icons.error_outline_rounded,
                  title: '加载失败',
                  subtitle: state.error!,
                ),
              ),
            ),
          )
        else if (state.items.isEmpty)
          SliverPadding(
            padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 36),
            sliver: SliverToBoxAdapter(
              child: DashboardCard(
                child: EmptyState(
                  icon: (q.activeFilterCount > 0 || q.hasCustomDate)
                      ? Icons.search_off_rounded
                      : Icons.receipt_long_rounded,
                  title: (q.activeFilterCount > 0 || q.hasCustomDate)
                      ? '没有匹配的调用记录'
                      : '这段时间暂无调用记录',
                ),
              ),
            ),
          )
        else if (useTable)
          SliverPadding(
            padding: EdgeInsets.symmetric(horizontal: hPad),
            sliver: DecoratedSliver(
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(QingyaRadius.md),
                border: Border.all(color: c.hairline),
                boxShadow: c.cardShadow,
              ),
              sliver: SliverPadding(
                padding: const EdgeInsets.all(1),
                sliver: SliverMainAxisGroup(
                  slivers: [
                    SliverToBoxAdapter(
                      child: Container(
                        height: 38,
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        decoration: BoxDecoration(
                          color: c.surfaceSubtle.withValues(alpha: 0.42),
                          borderRadius: const BorderRadius.vertical(
                            top: Radius.circular(QingyaRadius.md - 1),
                          ),
                          border: Border(
                            bottom: BorderSide(color: c.hairline, width: 0.8),
                          ),
                        ),
                        child: Row(
                          children: [
                            SizedBox(
                              width: ultraWide ? 100 : 88,
                              child: const _TableHeadCell(label: '时间'),
                            ),
                            const SizedBox(width: 10),
                            SizedBox(
                              width: ultraWide ? 180 : 134,
                              child: const _TableHeadCell(label: '渠道 / 设备'),
                            ),
                            const SizedBox(width: 10),
                            const Expanded(
                              child: _TableHeadCell(label: '模型'),
                            ),
                            const SizedBox(width: 10),
                            SizedBox(
                              width: ultraWide ? 96 : 74,
                              child: const _TableHeadCell(label: '思考等级'),
                            ),
                            const SizedBox(width: 10),
                            SizedBox(
                              width: ultraWide ? 164 : 118,
                              child: const _TableHeadCell(
                                label: '输入 / 上下文',
                                alignEnd: true,
                              ),
                            ),
                            if (ultraWide) ...[
                              const SizedBox(width: 10),
                              const SizedBox(
                                width: 112,
                                child: _TableHeadCell(
                                  label: '总消耗',
                                  alignEnd: true,
                                ),
                              ),
                            ],
                            const SizedBox(width: 10),
                            SizedBox(
                              width: ultraWide ? 124 : 86,
                              child: const _TableHeadCell(
                                label: '缓存',
                                alignEnd: true,
                              ),
                            ),
                            if (showTtftCol) ...[
                              const SizedBox(width: 10),
                              SizedBox(
                                width: ultraWide ? 84 : 62,
                                child: const _TableHeadCell(
                                  label: '首字',
                                  alignEnd: true,
                                ),
                              ),
                            ],
                            if (showTpsCol) ...[
                              const SizedBox(width: 10),
                              SizedBox(
                                width: ultraWide ? 108 : 82,
                                child: const _TableHeadCell(
                                  label: '速度',
                                  alignEnd: true,
                                ),
                              ),
                            ],
                            const SizedBox(width: 10),
                            SizedBox(
                              width: ultraWide ? 86 : 62,
                              child: const _TableHeadCell(
                                label: '耗时',
                                alignEnd: true,
                              ),
                            ),
                            const SizedBox(width: 10),
                            SizedBox(
                              width: ultraWide ? 96 : 74,
                              child: const _TableHeadCell(
                                label: '费用',
                                alignEnd: true,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    SliverList.builder(
                      itemCount: state.items.length,
                      itemBuilder: (context, i) {
                        final item = state.items[i];
                        final row = QingyaEntrance(
                          key: ValueKey(
                            'rec-${q.range.name}-${q.machineId}-${q.agent}-${item.dedupeKey}',
                          ),
                          index: i,
                          child: _RecordTableRow(
                            item: item,
                            showTtftCol: showTtftCol,
                            showTpsCol: showTpsCol,
                            ultraWide: ultraWide,
                            onTap: () => _openRecordDetail(item),
                          ),
                        );
                        final rowKey = ValueKey(item.dedupeKey);
                        if (i == 0) {
                          return KeyedSubtree(key: rowKey, child: row);
                        }
                        return Column(
                          key: rowKey,
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            const QingyaDashedDivider(horizontalIndent: 16),
                            row,
                          ],
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),
          ) else
          SliverPadding(
            padding: EdgeInsets.symmetric(horizontal: hPad),
            sliver: SliverList.builder(
              itemCount: state.items.length,
              itemBuilder: (context, i) {
                final item = state.items[i];
                return Padding(
                  key: ValueKey(item.dedupeKey),
                  padding: EdgeInsets.only(top: i == 0 ? 0 : 10),
                  child: _CompactRecordCard(
                    item: item,
                    showCache: showCardCache,
                    showContext: showCardContext,
                    showTtft: showTtftCol,
                    showTps: showTpsCol,
                    showDuration: showCardDuration,
                    showSaved: showCardSaved,
                    onTap: () => _openRecordDetail(item),
                  ),
                );
              },
            ),
          ),
        if (state.items.isNotEmpty)
          SliverPadding(
            padding: EdgeInsets.fromLTRB(hPad, 18, hPad, 36),
            sliver: SliverToBoxAdapter(
              child: Center(
                child: state.loadingMore
                    ? const Padding(
                        padding: EdgeInsets.all(8),
                        child: SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      )
                    : state.hasMore
                        ? OutlinedButton(
                            onPressed: () => unawaited(
                              ref
                                  .read(usageEventsRepositoryProvider.notifier)
                                  .loadMore(),
                            ),
                            child: Text(
                              '加载更多 (${state.items.length}/${formatCompactInt(state.total)})',
                            ),
                          )
                        : Text(
                            '共 ${formatCompactInt(state.total)} 条记录',
                            style: TextStyle(
                              fontSize: 12,
                              color: c.textTertiary,
                            ),
                          ),
              ),
            ),
          ),
      ],
    );

    final scrollBody = wide
        ? Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: kQingyaFluidMaxWidth),
              child: listContent,
            ),
          )
        : listContent;

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: '调用记录',
            loading: wide && state.loading,
            leading: !wide
                ? QingyaHeaderIconButton(
                    icon: Icons.arrow_back_ios_new_rounded,
                    tooltip: '返回',
                    onTap: () {
                      if (context.canPop()) {
                        context.pop();
                      } else {
                        context.go('/usage');
                      }
                    },
                  )
                : null,
            titleTrailing: wide && state.initialized
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2.5,
                        ),
                        decoration: BoxDecoration(
                          color: c.surfaceSubtle,
                          borderRadius:
                              BorderRadius.circular(QingyaRadius.pill),
                        ),
                        child: Text(
                          formatCompactInt(state.total),
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            fontFeatures: kTabularFigures,
                            color: c.textSecondary,
                          ),
                        ),
                      ),
                      if (wsConnected &&
                          q.range != UsageEventsRange.custom) ...[
                        const SizedBox(width: 6),
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            color: c.done,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ],
                    ],
                  )
                : null,
            actions: [
              if (expanded) rangeToggle,
              if (wide)
                QingyaHeaderIconButton(
                  icon: Icons.filter_list_rounded,
                  tooltip: '筛选',
                  badgeDot: extraFilterCount > 0,
                  badgeColor: c.primary,
                  onTap: () => _showFilterSheet(
                    q: q,
                    machines: machines,
                    agentOptions: agentOptions,
                    modelOptions: modelOptions,
                    machineValue: machineValue,
                    agentValue: agentValue,
                    modelValue: modelValue,
                  ),
                ),
              if (wide)
                QingyaAutoRefreshControl(
                  intervalProvider: recordsAutoRefreshProvider,
                  pendingCountProvider: recordsPendingNewCountProvider,
                  loading: state.loading,
                  onSelectInterval: (interval) => ref
                      .read(usageEventsRepositoryProvider.notifier)
                      .setAutoRefresh(interval),
                  onRefresh: () => ref
                      .read(usageEventsRepositoryProvider.notifier)
                      .refresh(forceFacets: true),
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
                        .read(usageEventsRepositoryProvider.notifier)
                        .refresh(forceFacets: true),
                    child: scrollBody,
                  ),
          ),
        ],
      ),
    );
  }
}

class _TableHeadCell extends StatelessWidget {
  const _TableHeadCell({
    required this.label,
    this.alignEnd = false,
  });

  final String label;
  final bool alignEnd;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Align(
      alignment: alignEnd ? Alignment.centerRight : Alignment.centerLeft,
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w500,
          color: c.textTertiary,
        ),
      ),
    );
  }
}

class _RecordTableRow extends StatelessWidget {
  const _RecordTableRow({
    required this.item,
    required this.showTtftCol,
    required this.showTpsCol,
    this.ultraWide = false,
    required this.onTap,
  });

  final UsageEventItem item;
  final bool showTtftCol;
  final bool showTpsCol;
  final bool ultraWide;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final at = item.occurredAt?.toLocal();
    final dateSub = at == null
        ? '—'
        : '${at.month.toString().padLeft(2, '0')}-${at.day.toString().padLeft(2, '0')}';

    return Material(
      color: Colors.transparent,
      child: InkWell(
        hoverColor: c.surfaceSubtle.withValues(alpha: 0.55),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
          child: Row(
            children: [
              SizedBox(
                width: ultraWide ? 100 : 88,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      formatClockTimeWithSeconds(item.occurredAt),
                      style: qingyaMonoStyle(
                        size: 12,
                        weight: FontWeight.w500,
                        color: c.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      dateSub,
                      style: TextStyle(
                        fontSize: 11,
                        fontFeatures: kTabularFigures,
                        color: c.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: ultraWide ? 180 : 134,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    AgentBadge(agent: item.agent, compact: true),
                    const SizedBox(height: 3),
                    Text(
                      item.displayMachine,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: c.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        ModelIcon(model: item.model, size: 15),
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            item.model,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: qingyaMonoStyle(
                              size: 12,
                              weight: FontWeight.w500,
                              color: c.textPrimary,
                              tabular: false,
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (item.hasResponseModel) ...[
                      const SizedBox(height: 2),
                      Padding(
                        padding: const EdgeInsets.only(left: 22),
                        child: _UpstreamModelTag(
                          responseModel: item.responseModel,
                          distinct: item.hasDistinctResponseModel,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: ultraWide ? 96 : 74,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: _ThinkingLevelPill(level: item.thinkingLevel),
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: ultraWide ? 164 : 118,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      '${formatTokens(item.inputTokens, empty: '0')} / ${formatTokens(item.outputTotal, empty: '0')}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        fontFeatures: kTabularFigures,
                        color: c.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            '上下文 ${formatTokens(item.totalContextTokens, empty: '0')}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10.5,
                              fontFeatures: kTabularFigures,
                              color: c.textTertiary,
                            ),
                          ),
                        ),
                        if (item.promptTier > 0) ...[
                          const SizedBox(width: 4),
                          _PromptTierPill(tier: item.promptTier),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              if (ultraWide) ...[
                const SizedBox(width: 10),
                SizedBox(
                  width: 112,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        formatTokens(item.realUsage, empty: '0'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          fontFeatures: kTabularFigures,
                          color: c.textPrimary,
                        ),
                      ),
                      if (item.cacheWriteTokens > 0) ...[
                        const SizedBox(height: 2),
                        Text(
                          '写 ${formatTokens(item.cacheWriteTokens, empty: '0')}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10.5,
                            fontFeatures: kTabularFigures,
                            color: c.textTertiary,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
              const SizedBox(width: 10),
              SizedBox(
                width: ultraWide ? 124 : 86,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      item.cacheHitTokens > 0
                          ? formatTokens(item.cacheHitTokens, empty: '0')
                          : '--',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        fontFeatures: kTabularFigures,
                        color: item.cacheHitTokens > 0
                            ? c.done
                            : c.textTertiary,
                      ),
                    ),
                    if (item.cacheSavedUsd != null &&
                        item.cacheSavedUsd! > 0) ...[
                      const SizedBox(height: 2),
                      Text(
                        '省 ${formatCacheSavedUsd(item.cacheSavedUsd)}',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontFeatures: kTabularFigures,
                          color: c.textTertiary,
                        ),
                      ),
                    ] else if (item.cacheHitRate != null) ...[
                      const SizedBox(height: 2),
                      Text(
                        formatPercent(item.cacheHitRate),
                        style: TextStyle(
                          fontSize: 11,
                          fontFeatures: kTabularFigures,
                          color: c.textTertiary,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (showTtftCol) ...[
                const SizedBox(width: 10),
                SizedBox(
                  width: ultraWide ? 84 : 62,
                  child: Text(
                    formatTtftMs(item.ttftMs),
                    textAlign: TextAlign.end,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: item.ttftMs > 0
                          ? FontWeight.w500
                          : FontWeight.w400,
                      fontFeatures: kTabularFigures,
                      color: c.ttftColor(item.ttftMs),
                    ),
                  ),
                ),
              ],
              if (showTpsCol) ...[
                const SizedBox(width: 10),
                SizedBox(
                  width: ultraWide ? 108 : 82,
                  child: Text(
                    formatTps(item.tps),
                    textAlign: TextAlign.end,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: item.tps != null && item.tps! > 0
                          ? FontWeight.w600
                          : FontWeight.w400,
                      fontFeatures: kTabularFigures,
                      color: c.tpsColor(item.tps),
                    ),
                  ),
                ),
              ],
              const SizedBox(width: 10),
              SizedBox(
                width: ultraWide ? 86 : 62,
                child: Text(
                  formatDurationMs(item.durationMs, empty: '--'),
                  textAlign: TextAlign.end,
                  style: TextStyle(
                    fontSize: 12,
                    fontFeatures: kTabularFigures,
                    color: item.durationMs > 0
                        ? c.textSecondary
                        : c.textTertiary,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: ultraWide ? 96 : 74,
                child: Text(
                  formatUsd(item.estimatedCostUsd, priced: item.priced),
                  textAlign: TextAlign.end,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    fontFeatures: kTabularFigures,
                    color: item.priced ? c.textPrimary : c.textTertiary,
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

class _CompactRecordCard extends StatelessWidget {
  const _CompactRecordCard({
    required this.item,
    required this.onTap,
    this.showCache = true,
    this.showContext = true,
    this.showTtft = true,
    this.showTps = true,
    this.showDuration = true,
    this.showSaved = true,
  });

  final UsageEventItem item;
  final VoidCallback onTap;
  final bool showCache;
  final bool showContext;
  final bool showTtft;
  final bool showTps;
  final bool showDuration;
  final bool showSaved;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final subTitle = item.displayMachine;

    // 按当前页存在列组织固定宽度槽位，宽卡片下纵向严丝合缝，窄屏自动回退 Wrap
    final slots = <({double width, Widget? child})>[
      (
        width: 94,
        child: Text(
          formatDateTimeCompact(item.occurredAt),
          style: qingyaMonoStyle(
            size: 11,
            color: c.textTertiary,
          ),
        ),
      ),
      (
        width: 114,
        child: Text(
          '入 ${formatTokens(item.inputTokens, empty: '0')} · 出 ${formatTokens(item.outputTotal, empty: '0')}',
          style: TextStyle(
            fontSize: 11.5,
            fontFeatures: kTabularFigures,
            color: c.textSecondary,
          ),
        ),
      ),
      if (showCache)
        (
          width: 62,
          child: item.cacheHitTokens > 0
              ? Text(
                  '缓 ${formatTokens(item.cacheHitTokens, empty: '0')}',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontFeatures: kTabularFigures,
                    color: c.done,
                  ),
                )
              : null,
        ),
      if (showContext)
        (
          width: 78,
          child: item.totalContextTokens > 0
              ? Text(
                  '上下文 ${formatTokens(item.totalContextTokens, empty: '0')}',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontFeatures: kTabularFigures,
                    color: c.textTertiary,
                  ),
                )
              : null,
        ),
      if (showTtft)
        (
          width: 72,
          child: item.ttftMs > 0
              ? Text(
                  '首字 ${formatTtftMs(item.ttftMs)}',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                    fontFeatures: kTabularFigures,
                    color: c.ttftColor(item.ttftMs),
                  ),
                )
              : null,
        ),
      if (showTps)
        (
          width: 72,
          child: item.tps != null && item.tps! > 0
              ? Text(
                  formatTps(item.tps),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    fontFeatures: kTabularFigures,
                    color: c.tpsColor(item.tps),
                  ),
                )
              : null,
        ),
      if (showDuration)
        (
          width: 50,
          child: item.durationMs > 0
              ? Text(
                  formatDurationMs(item.durationMs, empty: '--'),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontFeatures: kTabularFigures,
                    color: c.textTertiary,
                  ),
                )
              : null,
        ),
      if (showSaved)
        (
          width: 60,
          child: item.cacheSavedUsd != null && item.cacheSavedUsd! > 0
              ? Text(
                  '省 ${formatCacheSavedUsd(item.cacheSavedUsd)}',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontFeatures: kTabularFigures,
                    color: c.done,
                  ),
                )
              : null,
        ),
    ];

    return QingyaTapScale(
      onTap: onTap,
      child: Container(
        decoration: BoxDecoration(
          color: c.card,
          borderRadius: BorderRadius.circular(QingyaRadius.md),
          border: Border.all(color: c.hairline),
          boxShadow: c.cardShadow,
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.all(15),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 140),
                        child: AgentBadge(agent: item.agent, compact: true),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              children: [
                                ModelIcon(model: item.model, size: 14),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    item.model,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: qingyaMonoStyle(
                                      size: 12,
                                      weight: FontWeight.w500,
                                      color: c.textPrimary,
                                      tabular: false,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            if (item.hasResponseModel) ...[
                              const SizedBox(height: 2),
                              Padding(
                                padding: const EdgeInsets.only(left: 20),
                                child: _UpstreamModelTag(
                                  responseModel: item.responseModel,
                                  distinct: item.hasDistinctResponseModel,
                                  compact: true,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        formatUsd(item.estimatedCostUsd, priced: item.priced),
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          fontFeatures: kTabularFigures,
                          color: item.priced ? c.textPrimary : c.textTertiary,
                        ),
                      ),
                    ],
                  ),
                  if (subTitle.isNotEmpty ||
                      item.hasThinkingLevel ||
                      item.promptTier > 0) ...[
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Expanded(
                          child: subTitle.isNotEmpty
                              ? Text(
                                  subTitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    color: c.textSecondary,
                                  ),
                                )
                              : const SizedBox.shrink(),
                        ),
                        if (item.hasThinkingLevel) ...[
                          const SizedBox(width: 8),
                          _ThinkingLevelPill(
                            level: item.thinkingLevel,
                            compact: true,
                          ),
                        ],
                        if (item.promptTier > 0) ...[
                          const SizedBox(width: 8),
                          _PromptTierPill(tier: item.promptTier),
                        ],
                      ],
                    ),
                  ],
                  const SizedBox(height: 9),
                  const QingyaDashedDivider(),
                  const SizedBox(height: 8),
                  LayoutBuilder(
                    builder: (context, constraints) {
                      const gap = 10.0;
                      final textScale =
                          (MediaQuery.textScalerOf(context).scale(14) / 14)
                              .clamp(1.0, 2.0);
                      final requiredWidth = slots.fold<double>(
                            0,
                            (sum, slot) => sum + slot.width * textScale,
                          ) +
                          (slots.length > 1 ? (slots.length - 1) * gap : 0.0);

                      if (constraints.maxWidth >= requiredWidth) {
                        return Row(
                          children: [
                            for (var i = 0; i < slots.length; i++) ...[
                              if (i > 0) const SizedBox(width: gap),
                              SizedBox(
                                width: slots[i].width * textScale,
                                child: slots[i].child == null
                                    ? null
                                    : Align(
                                        alignment: Alignment.centerLeft,
                                        child: FittedBox(
                                          fit: BoxFit.scaleDown,
                                          alignment: Alignment.centerLeft,
                                          child: slots[i].child,
                                        ),
                                      ),
                              ),
                            ],
                          ],
                        );
                      }

                      // 手机窄屏下退回流式换行，杜绝多字段溢出
                      return Wrap(
                        spacing: 10,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          for (final slot in slots)
                            if (slot.child != null) slot.child!,
                        ],
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 单次调用详情视图（宽屏毛玻璃右侧抽屉 / 手机毛玻璃底部抽屉）。
class _RequestRecordDetailView extends StatelessWidget {
  const _RequestRecordDetailView({
    required this.item,
    required this.embeddedDrawer,
    required this.onFilterMachine,
    required this.onFilterAgent,
    required this.onFilterModel,
    required this.onFilterSession,
  });

  final UsageEventItem item;
  final bool embeddedDrawer;
  final ValueChanged<String> onFilterMachine;
  final ValueChanged<String> onFilterAgent;
  final ValueChanged<String> onFilterModel;
  final void Function(String sessionId, String label) onFilterSession;

  void _close(BuildContext context) {
    final stack = QingyaDrawerStack.maybeOf(context);
    if (stack != null) {
      stack.closeAll();
    } else {
      Navigator.of(context).pop();
    }
  }

  void _copy(BuildContext context, String label, String text) {
    unawaited(Clipboard.setData(ClipboardData(text: text)));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已复制$label'),
        duration: const Duration(milliseconds: 1400),
      ),
    );
  }

  void _openSession(BuildContext context, String targetSid, String label) {
    if (targetSid.trim().isEmpty) return;
    if (embeddedDrawer) {
      unawaited(
        showQingyaDetailDrawer(
          context,
          title: label.isNotEmpty ? label : targetSid,
          child: SessionDetailPage(
            machineId: item.machineId,
            agent: item.agent,
            sessionId: targetSid,
            embedded: true,
          ),
        ),
      );
    } else {
      Navigator.of(context).pop();
      context.push(
        '/sessions/${Uri.encodeComponent(item.machineId)}/${Uri.encodeComponent(item.agent)}/${Uri.encodeComponent(targetSid)}',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;

    return Column(
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(
            18,
            embeddedDrawer ? 14 : 6,
            12,
            10,
          ),
          child: Row(
            children: [
              Text(
                '调用详情',
                style: TextStyle(
                  fontSize: 16.5,
                  fontWeight: FontWeight.w600,
                  color: c.textPrimary,
                ),
              ),
              const Spacer(),
              AgentBadge(agent: item.agent, pill: true),
              const SizedBox(width: 8),
              QingyaHeaderIconButton(
                icon: Icons.close_rounded,
                tooltip: '关闭',
                onTap: () => _close(context),
              ),
            ],
          ),
        ),
        Divider(height: 1, color: c.divider),
        Expanded(
          child: QingyaScrollHost(
            builder: (context, scrollCtrl) => ListView(
              controller: scrollCtrl,
              physics: qingyaScrollPhysics(),
              cacheExtent: kQingyaScrollCacheExtent,
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 28),
              children: [
              DashboardCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        ModelIcon(
                          model: item.model,
                          size: 18,
                          framed: true,
                          frameSize: 28,
                          borderRadius: 8,
                        ),
                        const SizedBox(width: 9),
                        Expanded(
                          child: SelectableText(
                            item.model,
                            style: qingyaMonoStyle(
                              size: 15,
                              weight: FontWeight.w600,
                              color: c.textPrimary,
                              tabular: false,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: '复制模型名',
                          visualDensity: VisualDensity.compact,
                          onPressed: () => _copy(context, '模型名', item.model),
                          icon: Icon(
                            Icons.copy_rounded,
                            size: 15,
                            color: c.textTertiary,
                          ),
                        ),
                      ],
                    ),
                    if (item.hasResponseModel) ...[
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          Expanded(
                            child: _UpstreamModelTag(
                              responseModel: item.responseModel,
                              distinct: item.hasDistinctResponseModel,
                            ),
                          ),
                          IconButton(
                            tooltip: '复制上游返回模型',
                            visualDensity: VisualDensity.compact,
                            onPressed: () =>
                                _copy(context, '上游返回模型', item.responseModel),
                            icon: Icon(
                              Icons.copy_rounded,
                              size: 14,
                              color: c.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 4),
                    Text(
                      [
                        formatDateTimeCompact(item.occurredAt, includeYear: true),
                        item.displayMachine,
                        if (item.shortProject.isNotEmpty) item.shortProject,
                      ].join(' · '),
                      style: TextStyle(
                        fontSize: 12,
                        color: c.textSecondary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                    if (item.sessionTitle.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        item.sessionTitle,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w500,
                          color: c.textPrimary,
                        ),
                      ),
                    ],
                    if (item.sessionId.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          FilledButton.icon(
                            onPressed: () => _openSession(
                              context,
                              item.sessionId,
                              item.sessionTitle,
                            ),
                            icon: const Icon(Icons.open_in_new_rounded, size: 15),
                            label: const Text('查看所属会话'),
                          ),
                          if (item.parentSessionId.isNotEmpty)
                            OutlinedButton.icon(
                              onPressed: () => _openSession(
                                context,
                                item.parentSessionId,
                                item.parentSessionId,
                              ),
                              icon: const Icon(
                                Icons.account_tree_outlined,
                                size: 15,
                              ),
                              label: const Text('主会话'),
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 14),
              MetricStrip(
                items: [
                  MetricStripItem(
                    label: '本次费用',
                    value: formatUsd(item.estimatedCostUsd, priced: item.priced),
                  ),
                  MetricStripItem(
                    label: '总用量',
                    value: formatTokens(item.realUsage, empty: '0'),
                    accent: c.primary,
                  ),
                  MetricStripItem(
                    label: '缓存命中',
                    value: formatPercent(item.cacheHitRate),
                    accent: c.done,
                    subtext: item.cacheSavedUsd != null &&
                            item.cacheSavedUsd! > 0
                        ? '节省 ${formatCacheSavedUsd(item.cacheSavedUsd)}'
                        : null,
                  ),
                  MetricStripItem(
                    label: '耗时',
                    value: formatDurationMs(item.durationMs, empty: '--'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              CompactPerfStrip(
                items: [
                  CompactPerfItem(
                    label: '首字延时',
                    value: formatTtftMs(item.ttftMs),
                    accent: c.ttftColor(item.ttftMs),
                    valueColor: c.ttftColor(item.ttftMs),
                    tag: item.bufferedTail ? '尾包批冲' : null,
                    tooltip: item.bufferedTail ? '尾包批冲估算首字延时' : null,
                  ),
                  CompactPerfItem(
                    label: '生成速度',
                    value: formatTps(item.tps),
                    accent: c.tpsColor(item.tps),
                    valueColor: c.tpsColor(item.tps),
                  ),
                  CompactPerfItem(
                    label: '上下文',
                    value: formatTokens(item.totalContextTokens, empty: '--'),
                    accent: c.agentPi,
                    tag: formatPromptTierLabel(item.promptTier).isNotEmpty
                        ? formatPromptTierLabel(item.promptTier)
                        : null,
                  ),
                  CompactPerfItem(
                    label: '缓存节省',
                    value: formatCacheSavedUsd(item.cacheSavedUsd),
                    accent: c.done,
                  ),
                ],
              ),
              const SizedBox(height: 14),
              TokenCompositionCard(metrics: item.toUsageMetrics()),
              const SizedBox(height: 14),
              DashboardCard(
                title: '快捷筛选',
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilterPill(
                      label: '仅看此设备',
                      selected: false,
                      onTap: () {
                        _close(context);
                        onFilterMachine(item.machineId);
                      },
                    ),
                    FilterPill(
                      label: '仅看此渠道',
                      selected: false,
                      onTap: () {
                        _close(context);
                        onFilterAgent(item.agent);
                      },
                    ),
                    FilterPill(
                      label: '仅看此模型',
                      selected: false,
                      onTap: () {
                        _close(context);
                        onFilterModel(item.model);
                      },
                    ),
                    if (item.sessionId.isNotEmpty)
                      FilterPill(
                        label: '仅看此会话',
                        selected: false,
                        onTap: () {
                          _close(context);
                          onFilterSession(
                            item.sessionId,
                            item.sessionTitle.isNotEmpty
                                ? item.sessionTitle
                                : item.sessionId,
                          );
                        },
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              QingyaCollapsibleSection(
                title: '更多技术信息',
                child: Column(
                  children: [
                    _DetailKVRow(
                      label: '新增输入',
                      value: formatCompactInt(item.inputTokens),
                    ),
                    _DetailKVRow(
                      label: '输出',
                      value: formatCompactInt(item.outputTokens),
                    ),
                    if (item.reasoningTokens > 0)
                      _DetailKVRow(
                        label: '推理',
                        value: formatCompactInt(item.reasoningTokens),
                      ),
                    if (item.hasThinkingLevel)
                      _DetailKVRow(
                        label: '思考等级',
                        value: item.thinkingLevel,
                      ),
                    _DetailKVRow(
                      label: '缓存读取',
                      value: formatCompactInt(item.cacheHitTokens),
                    ),
                    _DetailKVRow(
                      label: '缓存写入',
                      value: formatCompactInt(item.cacheWriteTokens),
                    ),
                    _DetailKVRow(
                      label: '上下文输入',
                      value: formatCompactInt(item.totalContextTokens),
                    ),
                    _DetailKVRow(
                      label: '有效输出',
                      value: formatCompactInt(item.outputTotal),
                    ),
                    _DetailKVRow(
                      label: '首字延时',
                      value: formatTtftMs(item.ttftMs),
                    ),
                    _DetailKVRow(
                      label: '流式耗时',
                      value: formatDurationMs(item.streamingMs, empty: '--'),
                    ),
                    if (item.hasResponseModel)
                      _DetailKVRow(
                        label: '上游返回',
                        value: item.responseModel,
                        onCopy: () =>
                            _copy(context, '上游返回模型', item.responseModel),
                      ),
                    if (item.cwd.isNotEmpty)
                      _DetailKVRow(
                        label: '工作目录',
                        value: item.cwd,
                        onCopy: () => _copy(context, '工作目录', item.cwd),
                      ),
                    if (item.sessionId.isNotEmpty)
                      _DetailKVRow(
                        label: '会话编号',
                        value: item.sessionId,
                        onCopy: () => _copy(context, '会话编号', item.sessionId),
                      ),
                    _DetailKVRow(
                      label: '记录编号',
                      value: item.dedupeKey,
                      isLast: true,
                      onCopy: () => _copy(context, '记录编号', item.dedupeKey),
                    ),
                  ],
                ),
              ),
            ],
          ),
          ),
        ),
      ],
    );
  }
}

class _UpstreamModelTag extends StatelessWidget {
  const _UpstreamModelTag({
    required this.responseModel,
    required this.distinct,
    this.compact = false,
  });

  final String responseModel;
  final bool distinct;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final tip = distinct
        ? '上游返回模型：$responseModel'
        : '上游返回模型（与调用名一致）：$responseModel';
    return Tooltip(
      message: tip,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: EdgeInsets.symmetric(
              horizontal: compact ? 4 : 5,
              vertical: 1,
            ),
            decoration: BoxDecoration(
              color: distinct
                  ? c.workingSoft
                  : c.surfaceSubtle.withValues(alpha: 0.9),
              borderRadius: BorderRadius.circular(QingyaRadius.pill),
            ),
            child: Text(
              '上游',
              style: TextStyle(
                fontSize: compact ? 9 : 9.5,
                fontWeight: FontWeight.w600,
                color: distinct ? c.working : c.textTertiary,
              ),
            ),
          ),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              responseModel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: qingyaMonoStyle(
                size: compact ? 10.5 : 11,
                weight: distinct ? FontWeight.w500 : FontWeight.w400,
                color: distinct ? c.textSecondary : c.textTertiary,
                tabular: false,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ThinkingLevelPill extends StatelessWidget {
  const _ThinkingLevelPill({
    required this.level,
    this.compact = false,
  });

  final String level;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final clean = level.trim().toLowerCase();
    if (clean.isEmpty) {
      if (compact) return const SizedBox.shrink();
      return Text(
        '-',
        style: qingyaMonoStyle(
          size: 12,
          weight: FontWeight.w400,
          color: c.textTertiary,
          tabular: false,
        ),
      );
    }

    final (Color bg, Color fg) = switch (clean) {
      'xhigh' || 'max' || 'highest' => (c.confirmSoft, c.confirm),
      'high' || 'adaptive' || 'dynamic' => (c.workingSoft, c.working),
      _ => (c.surfaceSubtle.withValues(alpha: 0.9), c.textSecondary),
    };

    return Tooltip(
      message: '思考等级：$clean',
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: compact ? 6 : 7,
          vertical: compact ? 1.5 : 2,
        ),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
        ),
        child: Text(
          clean,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: qingyaMonoStyle(
            size: compact ? 10 : 10.5,
            weight: FontWeight.w600,
            color: fg,
            tabular: false,
          ),
        ),
      ),
    );
  }
}

class _PromptTierPill extends StatelessWidget {
  const _PromptTierPill({required this.tier});

  final int tier;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final label = formatPromptTierLabel(tier);
    if (label.isEmpty) return const SizedBox.shrink();
    final isHigh = tier >= 2;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: isHigh ? c.confirmSoft : c.workingSoft,
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 9.5,
          fontWeight: FontWeight.w600,
          color: isHigh ? c.confirm : c.working,
          fontFeatures: kTabularFigures,
        ),
      ),
    );
  }
}

class _DetailKVRow extends StatelessWidget {
  const _DetailKVRow({
    required this.label,
    required this.value,
    this.isLast = false,
    this.onCopy,
  });

  final String label;
  final String value;
  final bool isLast;
  final VoidCallback? onCopy;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 82,
                child: Text(
                  label,
                  style: TextStyle(fontSize: 12, color: c.textTertiary),
                ),
              ),
              Expanded(
                child: SelectableText(
                  value,
                  textAlign: TextAlign.end,
                  style: qingyaMonoStyle(
                    size: 11.5,
                    color: c.textSecondary,
                    tabular: false,
                  ),
                ),
              ),
              if (onCopy != null) ...[
                const SizedBox(width: 6),
                InkWell(
                  borderRadius: BorderRadius.circular(QingyaRadius.xs),
                  onTap: onCopy,
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(
                      Icons.copy_rounded,
                      size: 13.5,
                      color: c.textTertiary,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        if (!isLast) const QingyaDashedDivider(),
      ],
    );
  }
}

/// 轻芽柔色筛选胶囊：替代厚重默认 Material InputChip，清晰可一键清除。
class _QingyaFilterPill extends StatelessWidget {
  const _QingyaFilterPill({
    required this.label,
    required this.onRemove,
  });

  final String label;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 4, 6, 4),
      decoration: BoxDecoration(
        color: c.primarySoft.withValues(alpha: c.isDark ? 0.45 : 0.72),
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
        border: Border.all(
          color: c.primary.withValues(alpha: c.isDark ? 0.34 : 0.22),
          width: 0.7,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 180),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: c.primary,
              ),
            ),
          ),
          const SizedBox(width: 4),
          InkWell(
            borderRadius: BorderRadius.circular(QingyaRadius.pill),
            onTap: onRemove,
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: Icon(
                Icons.close_rounded,
                size: 13,
                color: c.primary.withValues(alpha: 0.85),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
