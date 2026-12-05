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
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/charts/token_composition_bar.dart';
import '../widgets/common/brand_mark.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/empty_state.dart';
import 'session_detail_page.dart';

/// 单次调用记录页（参考 oh-my-cpa 请求记录布局，融合轻芽极简观测台视觉）：
/// - 单行吸顶工具条（时间范围 + 设备 / 渠道 / 模型多维筛选 + 刷新）
/// - 筛选范围内的 4 格细线 KPI 指标带
/// - 桌面端高密度数据表 + 右侧叠层详情抽屉（支持无缝下钻所属会话详情）
/// - 手机端紧凑卡片 + 底部详情抽屉，游标分页无限加载
class RequestRecordsPage extends ConsumerStatefulWidget {
  const RequestRecordsPage({super.key});

  @override
  ConsumerState<RequestRecordsPage> createState() => _RequestRecordsPageState();
}

class _RequestRecordsPageState extends ConsumerState<RequestRecordsPage> {
  final _scrollCtrl = ScrollController();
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
      _eventsRepo.setPageVisible(true);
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
    _eventsRepo.setPageVisible(false);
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
    _searchDebounce = Timer(const Duration(milliseconds: 260), () {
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
        showModalBottomSheet<void>(
          context: context,
          isScrollControlled: true,
          useSafeArea: true,
          backgroundColor: Colors.transparent,
          builder: (ctx) => FractionallySizedBox(
            heightFactor: 0.88,
            child: ClipRRect(
              borderRadius:
                  const BorderRadius.vertical(top: Radius.circular(16)),
              child: detail,
            ),
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final viewport = viewportOf(context);
    final wide = viewport != QingyaViewport.compact;
    final expanded = viewport == QingyaViewport.expanded;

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
    final machines =
        ref.watch(statusRepositoryProvider.select((s) => s.machines));
    final wsConnected =
        ref.watch(statusRepositoryProvider.select((s) => s.connected));
    final usageAgents =
        ref.watch(usageRepositoryProvider.select((s) => s.availableAgents));
    final q = state.query;

    final machineIds = machines.map((m) => m.machineId).toSet();
    final machineValue = machineIds.contains(q.machineId) ? q.machineId : '';

    final mergedAgents = <String>[
      ...state.availableAgents,
      ...usageAgents,
    ];
    final agentOptions = buildUsageAgentOptions(mergedAgents, q.agent);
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

    final customBtn = Tooltip(
      message: '自定义日期范围',
      child: Material(
        color: q.range == UsageEventsRange.custom ? c.textPrimary : c.card,
        borderRadius: BorderRadius.circular(6),
        child: InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: () => _pickCustomRange(q),
          child: Container(
            height: 29,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: q.range == UsageEventsRange.custom
                    ? c.textPrimary
                    : c.border,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.date_range_rounded,
                  size: 13.5,
                  color: q.range == UsageEventsRange.custom
                      ? c.card
                      : c.textSecondary,
                ),
                if (q.range == UsageEventsRange.custom) ...[
                  const SizedBox(width: 4),
                  Text(
                    q.customDateLabel ?? '自定义',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: c.card,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );

    final machineFilter = _RecordPopupFilter<String>(
      icon: Icons.dns_outlined,
      value: machineValue,
      items: [
        const ('', '全部设备'),
        for (final mac in machines) (mac.machineId, mac.machineName),
      ],
      onChanged: (v) => _apply(q.copyWith(machineId: v)),
    );

    final agentFilter = _RecordPopupFilter<String>(
      icon: Icons.hub_outlined,
      value: agentValue,
      items: [
        const ('', '全部渠道'),
        for (final ag in agentOptions) (ag, agentDisplayName(ag)),
      ],
      onChanged: (v) => _apply(q.copyWith(agent: v)),
    );

    final modelFilter = _RecordPopupFilter<String>(
      icon: Icons.memory_rounded,
      value: modelValue,
      maxWidth: 140,
      items: [
        const ('', '全部模型'),
        for (final m in modelOptions) (m, m),
      ],
      onChanged: (v) => _apply(q.copyWith(model: v)),
    );

    final refreshBtn = SizedBox(
      width: 30,
      height: 29,
      child: Material(
        color: c.card,
        borderRadius: BorderRadius.circular(6),
        child: InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: state.loading
              ? null
              : () => ref
                  .read(usageEventsRepositoryProvider.notifier)
                  .refresh(forceFacets: true),
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: c.border),
            ),
            alignment: Alignment.center,
            child: state.loading
                ? SizedBox(
                    width: 13,
                    height: 13,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: c.textPrimary,
                    ),
                  )
                : Icon(
                    Icons.refresh_rounded,
                    size: 15,
                    color: c.textSecondary,
                  ),
          ),
        ),
      ),
    );

    Widget liveBadge() => Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: c.doneSoft,
            borderRadius: BorderRadius.circular(5),
            border: Border.all(color: c.done.withValues(alpha: 0.3)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  color: c.done,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 4),
              Text(
                '实时',
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w600,
                  color: c.done,
                ),
              ),
            ],
          ),
        );

    Widget totalBadge() => Container(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
          decoration: BoxDecoration(
            color: c.surfaceSubtle,
            borderRadius: BorderRadius.circular(5),
            border: Border.all(color: c.border),
          ),
          child: Text(
            '${formatCompactInt(state.total)} 条',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              fontFeatures: kTabularFigures,
              color: c.textSecondary,
            ),
          ),
        );

    Widget stickyHeader() => Container(
          decoration: BoxDecoration(
            color: c.card,
            border: Border(bottom: BorderSide(color: c.border)),
          ),
          child: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1400),
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: wide ? 24 : 14,
                  vertical: wide ? 10 : 9,
                ),
                child: expanded
                    ? Row(
                        children: [
                          Text(
                            '调用记录',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                              color: c.textPrimary,
                              letterSpacing: -0.3,
                            ),
                          ),
                          if (state.initialized) ...[
                            const SizedBox(width: 8),
                            totalBadge(),
                          ],
                          if (wsConnected &&
                              q.range != UsageEventsRange.custom) ...[
                            const SizedBox(width: 6),
                            liveBadge(),
                          ],
                          const Spacer(),
                          rangeToggle,
                          const SizedBox(width: 6),
                          customBtn,
                          const SizedBox(width: 8),
                          machineFilter,
                          const SizedBox(width: 6),
                          agentFilter,
                          const SizedBox(width: 6),
                          modelFilter,
                          const SizedBox(width: 6),
                          refreshBtn,
                        ],
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              if (!wide) ...[
                                const QingyaBrandMark(size: 22),
                                const SizedBox(width: 8),
                              ],
                              Text(
                                '调用记录',
                                style: TextStyle(
                                  fontSize: 16.5,
                                  fontWeight: FontWeight.w700,
                                  color: c.textPrimary,
                                  letterSpacing: -0.3,
                                ),
                              ),
                              if (state.initialized) ...[
                                const SizedBox(width: 8),
                                totalBadge(),
                              ],
                              if (wsConnected &&
                                  q.range != UsageEventsRange.custom) ...[
                                const SizedBox(width: 6),
                                liveBadge(),
                              ],
                              const Spacer(),
                              refreshBtn,
                            ],
                          ),
                          const SizedBox(height: 8),
                          SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: [
                                rangeToggle,
                                const SizedBox(width: 6),
                                customBtn,
                                const SizedBox(width: 6),
                                machineFilter,
                                const SizedBox(width: 6),
                                agentFilter,
                                const SizedBox(width: 6),
                                modelFilter,
                              ],
                            ),
                          ),
                        ],
                      ),
              ),
            ),
          ),
        );

    Widget buildSearchAndChips() {
      final hasActiveSession = q.sessionId.isNotEmpty;
      final hasFilters = q.activeFilterCount > 0 || q.hasCustomDate;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 36,
                  child: TextField(
                    controller: _searchCtrl,
                    onChanged: _onSearchChanged,
                    style: TextStyle(fontSize: 13, color: c.textPrimary),
                    decoration: InputDecoration(
                      hintText: '搜索模型、会话标题、项目目录、设备名或事件 ID…',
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
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                    ),
                  ),
                ),
              ),
              if (hasFilters) ...[
                const SizedBox(width: 8),
                SizedBox(
                  height: 36,
                  child: OutlinedButton.icon(
                    onPressed: () {
                      _searchCtrl.clear();
                      setState(() {});
                      unawaited(
                        ref
                            .read(usageEventsRepositoryProvider.notifier)
                            .resetFilters(),
                      );
                    },
                    icon: const Icon(Icons.filter_alt_off_rounded, size: 14),
                    label: const Text(
                      '重置',
                      style: TextStyle(fontSize: 12),
                    ),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      side: BorderSide(color: c.border),
                      foregroundColor: c.textSecondary,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
          if (hasActiveSession) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                _ActiveFilterTag(
                  icon: Icons.chat_bubble_outline_rounded,
                  label:
                      '会话: ${q.sessionLabel.isNotEmpty ? q.sessionLabel : q.sessionId}',
                  onRemove: () => _apply(q.copyWith(clearSession: true)),
                ),
              ],
            ),
          ],
        ],
      );
    }

    Widget buildMetricsStrip() {
      final sum = state.summary;
      if (sum == null) return const SizedBox.shrink();
      return MetricStrip(
        items: [
          MetricStripItem(
            label: '筛选调用数',
            value: formatCompactInt(sum.eventCount),
            accent: c.agentPi,
            subtext: '已加载 ${state.items.length} 条明细',
          ),
          MetricStripItem(
            label: '真实用量',
            value: formatTokens(sum.realUsage, empty: '0'),
            accent: c.primary,
            subtext:
                '入 ${formatTokens(sum.inputTokens, empty: '0')} · 出 ${formatTokens(sum.outputTotal, empty: '0')}',
          ),
          MetricStripItem(
            label: '估算费用',
            value: formatUsd(sum.estimatedCostUsd, priced: sum.priced),
            accent: c.agentOpencode,
            badge: sum.priced ? null : '部分未定价',
            subtext: sum.priced ? '实报优先 + 公开价估算' : '其余按已定价模型汇总',
          ),
          MetricStripItem(
            label: '缓存命中率',
            value: formatPercent(sum.cacheHitRate),
            accent: c.done,
            progress: sum.cacheHitRate,
            subtext: '命中 ${formatTokens(sum.cacheHitTokens, empty: '0')}',
          ),
        ],
      );
    }

    Widget buildRecordsSection() {
      if (state.loading && state.items.isEmpty) {
        return const Padding(
          padding: EdgeInsets.symmetric(vertical: 56),
          child: Center(child: CircularProgressIndicator(strokeWidth: 1.8)),
        );
      }
      if (state.error != null && state.items.isEmpty) {
        return DashboardCard(
          child: EmptyState(
            icon: Icons.error_outline_rounded,
            title: '调用记录加载失败',
            subtitle: state.error!,
          ),
        );
      }
      if (state.items.isEmpty) {
        final filtered = q.activeFilterCount > 0 || q.hasCustomDate;
        return DashboardCard(
          child: EmptyState(
            icon: filtered
                ? Icons.search_off_rounded
                : Icons.receipt_long_rounded,
            title: filtered ? '没有匹配的调用记录' : '这段时间还没有调用记录',
            subtitle: filtered
                ? '试试放宽时间范围或调整设备、渠道与模型筛选'
                : '监测端同步本机各代理日志后，每次调用明细会自动出现在这里',
          ),
        );
      }

      if (wide) {
        return Container(
          decoration: BoxDecoration(
            color: c.card,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: c.border),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 表头
              Container(
                height: 34,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                decoration: BoxDecoration(
                  color: c.surfaceSubtle,
                  border: Border(bottom: BorderSide(color: c.border)),
                ),
                child: const Row(
                  children: [
                    SizedBox(
                      width: 96,
                      child: _TableHeadCell(label: '时间'),
                    ),
                    SizedBox(width: 8),
                    SizedBox(
                      width: 152,
                      child: _TableHeadCell(label: '渠道 / 设备'),
                    ),
                    SizedBox(width: 8),
                    Expanded(
                      flex: 3,
                      child: _TableHeadCell(label: '模型'),
                    ),
                    SizedBox(width: 8),
                    Expanded(
                      flex: 3,
                      child: _TableHeadCell(label: '会话 / 项目'),
                    ),
                    SizedBox(width: 8),
                    SizedBox(
                      width: 112,
                      child: _TableHeadCell(label: '输入 / 输出', alignEnd: true),
                    ),
                    SizedBox(width: 8),
                    SizedBox(
                      width: 96,
                      child: _TableHeadCell(label: '缓存', alignEnd: true),
                    ),
                    SizedBox(width: 8),
                    SizedBox(
                      width: 66,
                      child: _TableHeadCell(label: '耗时', alignEnd: true),
                    ),
                    SizedBox(width: 8),
                    SizedBox(
                      width: 84,
                      child: _TableHeadCell(label: '费用', alignEnd: true),
                    ),
                  ],
                ),
              ),
              for (var i = 0; i < state.items.length; i++) ...[
                if (i > 0) Divider(height: 1, color: c.divider),
                _RecordTableRow(
                  item: state.items[i],
                  onTap: () => _openRecordDetail(state.items[i]),
                ),
              ],
            ],
          ),
        );
      }

      // 手机 / 窄窗紧凑卡片
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < state.items.length; i++) ...[
            if (i > 0) const SizedBox(height: 8),
            _CompactRecordCard(
              item: state.items[i],
              onTap: () => _openRecordDetail(state.items[i]),
            ),
          ],
        ],
      );
    }

    Widget buildFooter() {
      if (state.items.isEmpty) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.only(top: 14),
        child: Center(
          child: state.loadingMore
              ? const Padding(
                  padding: EdgeInsets.all(8),
                  child: SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 1.8),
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
                        '加载更多（已显示 ${state.items.length} / ${formatCompactInt(state.total)}）',
                        style: const TextStyle(fontSize: 12),
                      ),
                    )
                  : Text(
                      '已加载全部 ${formatCompactInt(state.total)} 条调用记录 · 基于本机日志统计，不含对话正文',
                      style: TextStyle(fontSize: 11, color: c.textTertiary),
                    ),
        ),
      );
    }

    final scrollBody = SingleChildScrollView(
      controller: _scrollCtrl,
      physics: const AlwaysScrollableScrollPhysics(
        parent: BouncingScrollPhysics(),
      ),
      padding: EdgeInsets.fromLTRB(
        wide ? 24 : 14,
        14,
        wide ? 24 : 14,
        32,
      ),
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1400),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              buildSearchAndChips(),
              if (state.summary != null) ...[
                const SizedBox(height: 12),
                buildMetricsStrip(),
              ],
              if (state.pendingNewCount > 0) ...[
                const SizedBox(height: 10),
                Align(
                  alignment: Alignment.center,
                  child: ActionChip(
                    avatar: Icon(
                      Icons.arrow_upward_rounded,
                      size: 14,
                      color: c.primary,
                    ),
                    label: Text(
                      '有 ${state.pendingNewCount} 条新调用记录 · 点击刷新',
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
              ],
              const SizedBox(height: 12),
              buildRecordsSection(),
              buildFooter(),
            ],
          ),
        ),
      ),
    );

    return Scaffold(
      backgroundColor: c.scaffold,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            stickyHeader(),
            Expanded(
              child: wide
                  ? scrollBody
                  : RefreshIndicator(
                      color: c.textPrimary,
                      onRefresh: () => ref
                          .read(usageEventsRepositoryProvider.notifier)
                          .refresh(forceFacets: true),
                      child: scrollBody,
                    ),
            ),
          ],
        ),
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
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: c.textTertiary,
        ),
      ),
    );
  }
}

class _RecordTableRow extends StatelessWidget {
  const _RecordTableRow({
    required this.item,
    required this.onTap,
  });

  final UsageEventItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final at = item.occurredAt?.toLocal();
    final dateSub = at == null
        ? '—'
        : '${at.month.toString().padLeft(2, '0')}-${at.day.toString().padLeft(2, '0')}';
    final sessionLabel = item.sessionTitle.trim().isNotEmpty
        ? item.sessionTitle.trim()
        : (item.sessionId.isNotEmpty ? item.sessionId : '—');
    final projectLabel = item.shortProject;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        hoverColor: c.surfaceSubtle.withValues(alpha: 0.65),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          child: Row(
            children: [
              // 时间
              SizedBox(
                width: 96,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      formatClockTimeWithSeconds(item.occurredAt),
                      style: TextStyle(
                        fontSize: 12,
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.w600,
                        fontFeatures: kTabularFigures,
                        color: c.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      dateSub,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontFeatures: kTabularFigures,
                        color: c.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              // 渠道 / 设备
              SizedBox(
                width: 152,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    AgentBadge(agent: item.agent, compact: true),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        Icon(
                          Icons.dns_outlined,
                          size: 11,
                          color: c.textTertiary,
                        ),
                        const SizedBox(width: 3),
                        Expanded(
                          child: Text(
                            item.displayMachine,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: c.textSecondary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              // 模型
              Expanded(
                flex: 3,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.model,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                    if (item.promptTier > 0 ||
                        item.isTurnStart ||
                        item.parentSessionId.isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Wrap(
                        spacing: 4,
                        runSpacing: 2,
                        children: [
                          if (item.promptTier >= 2)
                            _MiniTag(
                              label: '>200k',
                              fg: c.working,
                              bg: c.workingSoft,
                            )
                          else if (item.promptTier == 1)
                            _MiniTag(
                              label: '>128k',
                              fg: c.working,
                              bg: c.workingSoft,
                            ),
                          if (item.parentSessionId.isNotEmpty)
                            _MiniTag(
                              label: '子代理',
                              fg: c.agentPi,
                              bg: c.agentPiSoft,
                            ),
                          if (item.isTurnStart)
                            _MiniTag(
                              label: '新轮次',
                              fg: c.primary,
                              bg: c.primarySoft,
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              // 会话 / 项目
              Expanded(
                flex: 3,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      sessionLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: c.textPrimary,
                      ),
                    ),
                    if (projectLabel.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        projectLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10.5,
                          fontFamily: 'monospace',
                          color: c.textTertiary,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              // 输入 / 输出
              SizedBox(
                width: 112,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      '${formatTokens(item.inputTokens, empty: '0')} / ${formatTokens(item.outputTotal, empty: '0')}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        fontFeatures: kTabularFigures,
                        color: c.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      item.reasoningTokens > 0
                          ? '思考 ${formatTokens(item.reasoningTokens, empty: '0')}'
                          : '总 ${formatTokens(item.realUsage, empty: '0')}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontFeatures: kTabularFigures,
                        color: c.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              // 缓存
              SizedBox(
                width: 96,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      item.cacheHitTokens > 0
                          ? formatTokens(item.cacheHitTokens, empty: '0')
                          : '—',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        fontFeatures: kTabularFigures,
                        color: item.cacheHitTokens > 0
                            ? c.done
                            : c.textTertiary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      item.cacheHitRate != null
                          ? '命中 ${formatPercent(item.cacheHitRate)}'
                          : (item.cacheWriteTokens > 0
                              ? '写 ${formatTokens(item.cacheWriteTokens, empty: '0')}'
                              : '—'),
                      style: TextStyle(
                        fontSize: 10.5,
                        fontFeatures: kTabularFigures,
                        color: c.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              // 耗时
              SizedBox(
                width: 66,
                child: Text(
                  formatDurationMs(item.durationMs),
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
              const SizedBox(width: 8),
              // 费用
              SizedBox(
                width: 84,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      formatUsd(item.estimatedCostUsd, priced: item.priced),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        fontFeatures: kTabularFigures,
                        color: item.priced ? c.textPrimary : c.textTertiary,
                      ),
                    ),
                    if (item.costSource == 'reported') ...[
                      const SizedBox(height: 2),
                      Text(
                        '实报',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: c.done,
                        ),
                      ),
                    ],
                  ],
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
  });

  final UsageEventItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final subTitle = [
      item.displayMachine,
      if (item.sessionTitle.trim().isNotEmpty)
        item.sessionTitle.trim()
      else if (item.shortProject.isNotEmpty)
        item.shortProject,
    ].join(' · ');

    return Material(
      color: c.card,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: c.border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  AgentBadge(agent: item.agent, compact: true),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      item.model,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    formatUsd(item.estimatedCostUsd, priced: item.priced),
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      fontFeatures: kTabularFigures,
                      color: item.priced ? c.textPrimary : c.textTertiary,
                    ),
                  ),
                ],
              ),
              if (subTitle.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  subTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: c.textSecondary,
                  ),
                ),
              ],
              const SizedBox(height: 7),
              Row(
                children: [
                  Text(
                    formatDateTimeCompact(item.occurredAt),
                    style: TextStyle(
                      fontSize: 11,
                      fontFamily: 'monospace',
                      fontFeatures: kTabularFigures,
                      color: c.textTertiary,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    '入 ${formatTokens(item.inputTokens, empty: '0')} · 出 ${formatTokens(item.outputTotal, empty: '0')}',
                    style: TextStyle(
                      fontSize: 11,
                      fontFeatures: kTabularFigures,
                      color: c.textSecondary,
                    ),
                  ),
                  if (item.cacheHitTokens > 0) ...[
                    Text(
                      ' · 缓 ${formatTokens(item.cacheHitTokens, empty: '0')}',
                      style: TextStyle(
                        fontSize: 11,
                        fontFeatures: kTabularFigures,
                        color: c.done,
                      ),
                    ),
                  ],
                  if (item.durationMs > 0) ...[
                    Text(
                      ' · ${formatDurationMs(item.durationMs)}',
                      style: TextStyle(
                        fontSize: 11,
                        fontFeatures: kTabularFigures,
                        color: c.textTertiary,
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 单次调用详情视图（宽屏嵌入右侧抽屉 / 手机作为底部弹层）。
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
    final costLabel = switch (item.costSource) {
      'reported' => '工具实报',
      'estimated' => '价表估算',
      _ => '未定价',
    };
    final costColor = switch (item.costSource) {
      'reported' => c.done,
      'estimated' => c.primary,
      _ => c.textTertiary,
    };
    final costBg = switch (item.costSource) {
      'reported' => c.doneSoft,
      'estimated' => c.primarySoft,
      _ => c.surfaceSubtle,
    };
    final tierLabel = switch (item.promptTier) {
      2 => '>200k 阶梯',
      1 => '>128k 阶梯',
      _ => '常规上下文',
    };

    return Scaffold(
      backgroundColor: c.scaffold,
      body: SafeArea(
        top: !embeddedDrawer,
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
              decoration: BoxDecoration(
                color: c.card,
                border: Border(bottom: BorderSide(color: c.border)),
              ),
              child: Row(
                children: [
                  Text(
                    '调用详情',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: c.textPrimary,
                    ),
                  ),
                  const SizedBox(width: 8),
                  _MiniTag(label: costLabel, fg: costColor, bg: costBg),
                  const Spacer(),
                  AgentBadge(agent: item.agent, compact: true),
                  const SizedBox(width: 4),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: () => _close(context),
                    visualDensity: VisualDensity.compact,
                    icon: Icon(
                      Icons.close_rounded,
                      size: 18,
                      color: c.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                physics: const BouncingScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 28),
                children: [
                  // 模型与核心指标卡
                  DashboardCard(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: SelectableText(
                                item.model,
                                style: TextStyle(
                                  fontSize: 15,
                                  fontFamily: 'monospace',
                                  fontWeight: FontWeight.w700,
                                  color: c.textPrimary,
                                ),
                              ),
                            ),
                            IconButton(
                              tooltip: '复制模型名',
                              visualDensity: VisualDensity.compact,
                              onPressed: () =>
                                  _copy(context, '模型名', item.model),
                              icon: Icon(
                                Icons.copy_rounded,
                                size: 14,
                                color: c.textTertiary,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              formatDateTimeCompact(
                                item.occurredAt,
                                includeYear: true,
                              ),
                              style: TextStyle(
                                fontSize: 11.5,
                                fontFamily: 'monospace',
                                fontFeatures: kTabularFigures,
                                color: c.textSecondary,
                              ),
                            ),
                            _MiniTag(
                              label: tierLabel,
                              fg: item.promptTier > 0
                                  ? c.working
                                  : c.textSecondary,
                              bg: item.promptTier > 0
                                  ? c.workingSoft
                                  : c.surfaceSubtle,
                            ),
                            if (item.isTurnStart)
                              _MiniTag(
                                label: '新对话轮次',
                                fg: c.primary,
                                bg: c.primarySoft,
                              ),
                            if (item.parentSessionId.isNotEmpty)
                              _MiniTag(
                                label: '子代理调用',
                                fg: c.agentPi,
                                bg: c.agentPiSoft,
                              ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Divider(height: 1, color: c.divider),
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              child: _DetailStatCell(
                                label: '本次费用',
                                value: formatUsd(
                                  item.estimatedCostUsd,
                                  priced: item.priced,
                                ),
                              ),
                            ),
                            Expanded(
                              child: _DetailStatCell(
                                label: '真实用量',
                                value: formatTokens(item.realUsage, empty: '0'),
                              ),
                            ),
                            Expanded(
                              child: _DetailStatCell(
                                label: '缓存命中',
                                value: formatPercent(item.cacheHitRate),
                              ),
                            ),
                            Expanded(
                              child: _DetailStatCell(
                                label: '调用耗时',
                                value: formatDurationMs(item.durationMs),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  // 词元构成条（复用现有图表组件）
                  TokenCompositionCard(metrics: item.toUsageMetrics()),
                  const SizedBox(height: 12),
                  // 词元明细表
                  DashboardCard(
                    title: '词元明细',
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      children: [
                        _DetailKVRow(
                          label: '非缓存输入',
                          value: formatCompactInt(item.inputTokens),
                          mono: true,
                        ),
                        _DetailKVRow(
                          label: '输出',
                          value: formatCompactInt(item.outputTokens),
                          mono: true,
                        ),
                        if (item.reasoningTokens > 0)
                          _DetailKVRow(
                            label: '思考推理',
                            value: formatCompactInt(item.reasoningTokens),
                            mono: true,
                          ),
                        _DetailKVRow(
                          label: '缓存读取',
                          value: formatCompactInt(item.cacheHitTokens),
                          mono: true,
                        ),
                        _DetailKVRow(
                          label: '缓存写入',
                          value: item.cacheWrite1hTokens > 0
                              ? '${formatCompactInt(item.cacheWriteTokens)}（5m ${formatCompactInt(item.cacheWrite5mTokens)} / 1h ${formatCompactInt(item.cacheWrite1hTokens)}）'
                              : formatCompactInt(item.cacheWriteTokens),
                          mono: true,
                        ),
                        _DetailKVRow(
                          label: '真实用量合计',
                          value: formatCompactInt(item.realUsage),
                          mono: true,
                          bold: true,
                          isLast: true,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  // 归属上下文
                  DashboardCard(
                    title: '设备与会话归属',
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _DetailKVRow(
                          label: '设备',
                          value: item.machineName.isNotEmpty &&
                                  item.machineName != item.machineId
                              ? '${item.machineName}（${item.machineId}）'
                              : item.displayMachine,
                        ),
                        _DetailKVRow(
                          label: '渠道',
                          value:
                              '${agentDisplayName(item.agent)}（${item.agent}）',
                        ),
                        if (item.sessionTitle.isNotEmpty)
                          _DetailKVRow(
                            label: '会话标题',
                            value: item.sessionTitle,
                          ),
                        if (item.sessionId.isNotEmpty)
                          _DetailKVRow(
                            label: '会话 ID',
                            value: item.sessionId,
                            mono: true,
                            onCopy: () =>
                                _copy(context, '会话 ID', item.sessionId),
                          ),
                        if (item.parentSessionId.isNotEmpty)
                          _DetailKVRow(
                            label: '父会话 ID',
                            value: item.parentSessionId,
                            mono: true,
                            onCopy: () => _copy(
                              context,
                              '父会话 ID',
                              item.parentSessionId,
                            ),
                          ),
                        if (item.cwd.isNotEmpty)
                          _DetailKVRow(
                            label: '工作目录',
                            value: item.cwd,
                            mono: true,
                            onCopy: () => _copy(context, '工作目录', item.cwd),
                          ),
                        _DetailKVRow(
                          label: '事件去重键',
                          value: item.dedupeKey,
                          mono: true,
                          isLast: true,
                          onCopy: () =>
                              _copy(context, '事件去重键', item.dedupeKey),
                        ),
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
                                icon: const Icon(
                                  Icons.open_in_new_rounded,
                                  size: 14,
                                ),
                                label: const Text(
                                  '查看所属会话详情',
                                  style: TextStyle(fontSize: 12),
                                ),
                                style: FilledButton.styleFrom(
                                  minimumSize: const Size(0, 34),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                  ),
                                ),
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
                                    size: 14,
                                  ),
                                  label: const Text(
                                    '查看主会话',
                                    style: TextStyle(fontSize: 12),
                                  ),
                                  style: OutlinedButton.styleFrom(
                                    minimumSize: const Size(0, 34),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  // 快捷筛选联动
                  DashboardCard(
                    title: '按此记录快速筛选',
                    padding: const EdgeInsets.all(14),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        _QuickFilterBtn(
                          label: '仅看此设备',
                          icon: Icons.dns_outlined,
                          onTap: () {
                            _close(context);
                            onFilterMachine(item.machineId);
                          },
                        ),
                        _QuickFilterBtn(
                          label: '仅看此渠道',
                          icon: Icons.hub_outlined,
                          onTap: () {
                            _close(context);
                            onFilterAgent(item.agent);
                          },
                        ),
                        _QuickFilterBtn(
                          label: '仅看此模型',
                          icon: Icons.memory_rounded,
                          onTap: () {
                            _close(context);
                            onFilterModel(item.model);
                          },
                        ),
                        if (item.sessionId.isNotEmpty)
                          _QuickFilterBtn(
                            label: '仅看此会话',
                            icon: Icons.chat_bubble_outline_rounded,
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
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DetailStatCell extends StatelessWidget {
  const _DetailStatCell({
    required this.label,
    required this.value,
  });

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(fontSize: 11, color: c.textTertiary),
        ),
        const SizedBox(height: 3),
        Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w700,
            fontFeatures: kTabularFigures,
            color: c.textPrimary,
          ),
        ),
      ],
    );
  }
}

class _DetailKVRow extends StatelessWidget {
  const _DetailKVRow({
    required this.label,
    required this.value,
    this.mono = false,
    this.bold = false,
    this.isLast = false,
    this.onCopy,
  });

  final String label;
  final String value;
  final bool mono;
  final bool bold;
  final bool isLast;
  final VoidCallback? onCopy;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 7),
      decoration: isLast
          ? null
          : BoxDecoration(
              border: Border(bottom: BorderSide(color: c.divider)),
            ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 92,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                color: c.textSecondary,
              ),
            ),
          ),
          Expanded(
            child: SelectableText(
              value,
              textAlign: TextAlign.end,
              style: TextStyle(
                fontSize: mono ? 11.5 : 12,
                fontFamily: mono ? 'monospace' : null,
                fontWeight: bold ? FontWeight.w700 : FontWeight.w500,
                fontFeatures: kTabularFigures,
                color: c.textPrimary,
              ),
            ),
          ),
          if (onCopy != null) ...[
            const SizedBox(width: 4),
            InkWell(
              borderRadius: BorderRadius.circular(4),
              onTap: onCopy,
              child: Padding(
                padding: const EdgeInsets.all(2),
                child: Icon(
                  Icons.copy_rounded,
                  size: 13,
                  color: c.textTertiary,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _MiniTag extends StatelessWidget {
  const _MiniTag({
    required this.label,
    required this.fg,
    required this.bg,
  });

  final String label;
  final Color fg;
  final Color bg;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 1.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w600,
          color: fg,
          height: 1.1,
        ),
      ),
    );
  }
}

class _ActiveFilterTag extends StatelessWidget {
  const _ActiveFilterTag({
    required this.icon,
    required this.label,
    required this.onRemove,
  });

  final IconData icon;
  final String label;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.fromLTRB(8, 4, 5, 4),
      decoration: BoxDecoration(
        color: c.primarySoft,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: c.primary.withValues(alpha: 0.25)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12.5, color: c.primary),
          const SizedBox(width: 5),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 260),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: c.primary,
              ),
            ),
          ),
          const SizedBox(width: 4),
          InkWell(
            borderRadius: BorderRadius.circular(4),
            onTap: onRemove,
            child: Icon(Icons.close_rounded, size: 14, color: c.primary),
          ),
        ],
      ),
    );
  }
}

class _QuickFilterBtn extends StatelessWidget {
  const _QuickFilterBtn({
    required this.label,
    required this.icon,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Material(
      color: c.surfaceSubtle,
      borderRadius: BorderRadius.circular(6),
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: c.border),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 13.5, color: c.textSecondary),
              const SizedBox(width: 5),
              Text(
                label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: c.textPrimary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RecordPopupFilter<T> extends StatelessWidget {
  const _RecordPopupFilter({
    required this.icon,
    required this.value,
    required this.items,
    required this.onChanged,
    this.maxWidth = 108,
  });

  final IconData icon;
  final T value;
  final List<(T, String)> items;
  final ValueChanged<T> onChanged;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    var label = '';
    for (final (v, text) in items) {
      if (v == value) {
        label = text;
        break;
      }
    }
    return PopupMenuButton<T>(
      initialValue: value,
      onSelected: onChanged,
      itemBuilder: (_) => [
        for (final (v, text) in items)
          PopupMenuItem<T>(
            value: v,
            height: 34,
            child: Row(
              children: [
                if (v == value)
                  Icon(Icons.check_rounded, size: 14, color: c.textPrimary)
                else
                  const SizedBox(width: 14),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    text,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight:
                          v == value ? FontWeight.w600 : FontWeight.w400,
                      color: c.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
      child: Container(
        height: 29,
        padding: const EdgeInsets.symmetric(horizontal: 9),
        decoration: BoxDecoration(
          color: c.card,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: c.border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13.5, color: c.textTertiary),
            const SizedBox(width: 5),
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxWidth),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: c.textPrimary,
                ),
              ),
            ),
            const SizedBox(width: 2),
            Icon(Icons.expand_more_rounded, size: 14, color: c.textTertiary),
          ],
        ),
      ),
    );
  }
}
