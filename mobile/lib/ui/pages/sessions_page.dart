import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/repo/session_history_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../data/repo/usage_repository.dart';
import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/empty_state.dart';
import '../widgets/session_card.dart';
import 'session_detail_page.dart';

enum _SessionsMode { history, live }

enum _SessionStatusFilter { all, confirm, working, done }

enum _SessionSort { updated, usage, duration }

/// 统一会话浏览器（v3）：
/// - 默认进入「全部历史」：桌面端采用高密度可排序数据表（列头点击排序）+ 实时活跃优先横带 + 右侧叠层详情抽屉
/// - 手机端采用精简筛选底板 + 紧凑会话卡片
/// - 支持从「总览」和「用量」跨页带条件跳转（日期 / 渠道 / 设备 / 关键词）
class SessionsPage extends ConsumerStatefulWidget {
  const SessionsPage({super.key});

  @override
  ConsumerState<SessionsPage> createState() => _SessionsPageState();
}

class _SessionsPageState extends ConsumerState<SessionsPage> {
  final _liveSearchCtrl = TextEditingController();
  final _histSearchCtrl = TextEditingController();
  final _scrollCtrl = ScrollController();
  Timer? _searchDebounce;

  String _liveQuery = '';
  _SessionStatusFilter _statusFilter = _SessionStatusFilter.all;
  String _agentFilter = '';
  String _machineFilter = '';
  bool _includeIdle = false;
  _SessionSort _liveSort = _SessionSort.updated;
  bool _liveBannerDismissed = false;

  @override
  void initState() {
    super.initState();
    _scrollCtrl.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final q = ref.read(sessionHistoryRepositoryProvider).query.query;
      if (q.isNotEmpty && _histSearchCtrl.text != q) {
        _histSearchCtrl.text = q;
      }
      unawaited(
        ref.read(sessionHistoryRepositoryProvider.notifier).ensureLoaded(),
      );
    });
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _scrollCtrl.removeListener(_onScroll);
    _scrollCtrl.dispose();
    _liveSearchCtrl.dispose();
    _histSearchCtrl.dispose();
    super.dispose();
  }

  void _onScroll() {
    final preferHistory = ref.read(sessionsPreferHistoryProvider);
    if (!preferHistory || !_scrollCtrl.hasClients) return;
    final pos = _scrollCtrl.position;
    if (pos.pixels >= pos.maxScrollExtent - 240) {
      unawaited(ref.read(sessionHistoryRepositoryProvider.notifier).loadMore());
    }
  }

  void _switchMode(_SessionsMode next) {
    final wantHistory = next == _SessionsMode.history;
    if (ref.read(sessionsPreferHistoryProvider) == wantHistory) return;
    ref.read(sessionsPreferHistoryProvider.notifier).state = wantHistory;
    if (wantHistory) {
      unawaited(
        ref.read(sessionHistoryRepositoryProvider.notifier).ensureLoaded(),
      );
    }
  }

  void _openSessionById(
    BuildContext context, {
    required String machineId,
    required String agent,
    required String sessionId,
    required String title,
  }) {
    if (isWideLayout(context)) {
      unawaited(
        showQingyaDetailDrawer(
          context,
          title: title,
          child: SessionDetailPage(
            machineId: machineId,
            agent: agent,
            sessionId: sessionId,
            embedded: true,
          ),
        ),
      );
    } else {
      context.push(
        '/sessions/${Uri.encodeComponent(machineId)}/${Uri.encodeComponent(agent)}/${Uri.encodeComponent(sessionId)}',
      );
    }
  }

  void _openSession(BuildContext context, Session s) {
    _openSessionById(
      context,
      machineId: s.machineId,
      agent: s.agent,
      sessionId: s.sessionId,
      title: s.title,
    );
  }

  void _onHistorySearchChanged(String raw) {
    setState(() {});
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 260), () {
      if (!mounted) return;
      final cur = ref.read(sessionHistoryRepositoryProvider).query;
      unawaited(
        ref
            .read(sessionHistoryRepositoryProvider.notifier)
            .setQuery(cur.copyWith(query: raw)),
      );
    });
  }

  String _historyRangeLabel(SessionHistoryRange r) => switch (r) {
        SessionHistoryRange.all => '全部时间',
        SessionHistoryRange.today => '今天',
        SessionHistoryRange.day7 => '近7天',
        SessionHistoryRange.day30 => '近30天',
      };

  Future<void> _showMobileFilterSheet({
    required SessionHistoryQueryState hq,
    required List<String> agentOptions,
    required List<Machine> machines,
  }) async {
    var range = hq.range;
    var agent = hq.agent;
    var machineId = hq.machineId;
    var sort = hq.sort;
    var rollup = hq.rollupSubagents;
    var clearCustom = false;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            final c = ctx.qingya;
            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 18),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Text(
                            '筛选历史会话',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: c.textPrimary,
                            ),
                          ),
                          const Spacer(),
                          TextButton(
                            onPressed: () => setModalState(() {
                              range = SessionHistoryRange.all;
                              agent = '';
                              machineId = '';
                              sort = 'last_at';
                              rollup = true;
                              clearCustom = true;
                            }),
                            child: const Text('重置'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Text(
                        '时间范围',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: c.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final r in SessionHistoryRange.values)
                            FilterPill(
                              label: _historyRangeLabel(r),
                              selected: !hq.hasCustomDate || clearCustom
                                  ? range == r
                                  : false,
                              onTap: () => setModalState(() {
                                range = r;
                                clearCustom = true;
                              }),
                            ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Text(
                        '排序方式',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: c.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final (k, lbl) in const [
                            ('last_at', '最近活跃'),
                            ('real_usage', '按消耗'),
                            ('cost', '按费用'),
                            ('duration', '按耗时'),
                          ])
                            FilterPill(
                              label: lbl,
                              selected: sort == k,
                              onTap: () => setModalState(() => sort = k),
                            ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Text(
                        '代理渠道',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: c.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          FilterPill(
                            label: '全部渠道',
                            selected: agent.isEmpty,
                            onTap: () => setModalState(() => agent = ''),
                          ),
                          for (final a in agentOptions)
                            FilterPill(
                              label: agentDisplayName(a),
                              selected: agent == a,
                              dotColor: c.agentColor(a),
                              onTap: () => setModalState(() => agent = a),
                            ),
                        ],
                      ),
                      if (machines.isNotEmpty) ...[
                        const SizedBox(height: 12),
                        Text(
                          '设备节点',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: c.textSecondary,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            FilterPill(
                              label: '全部设备',
                              selected: machineId.isEmpty,
                              onTap: () => setModalState(() => machineId = ''),
                            ),
                            for (final m in machines)
                              FilterPill(
                                label: m.machineName,
                                selected: machineId == m.machineId,
                                onTap: () =>
                                    setModalState(() => machineId = m.machineId),
                              ),
                          ],
                        ),
                      ],
                      const SizedBox(height: 10),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        title: const Text(
                          '主子代理自动归并',
                          style: TextStyle(fontSize: 13),
                        ),
                        value: rollup,
                        onChanged: (v) => setModalState(() => rollup = v),
                      ),
                      const SizedBox(height: 12),
                      FilledButton(
                        onPressed: () {
                          Navigator.of(ctx).pop();
                          unawaited(
                            ref
                                .read(sessionHistoryRepositoryProvider.notifier)
                                .setQuery(
                                  hq.copyWith(
                                    range: range,
                                    agent: agent,
                                    machineId: machineId,
                                    sort: sort,
                                    rollupSubagents: rollup,
                                    clearCustomDate: clearCustom,
                                  ),
                                ),
                          );
                        },
                        child: const Text('应用筛选'),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final width = MediaQuery.sizeOf(context).width;
    final wide = isWideLayout(context);
    final useTable = width >= 900;

    final preferHistory = ref.watch(sessionsPreferHistoryProvider);
    final mode = preferHistory ? _SessionsMode.history : _SessionsMode.live;
    final status = ref.watch(statusRepositoryProvider);
    final hist = ref.watch(sessionHistoryRepositoryProvider);
    final usageAgents = ref.watch(usageRepositoryProvider).availableAgents;
    final machines = status.machines;
    final machineMap = {for (final m in machines) m.machineId: m.machineName};

    // 当从用量页带关键词跳转过来时，同步输入框显示
    if (hist.query.query != _histSearchCtrl.text &&
        !(_searchDebounce?.isActive ?? false)) {
      _histSearchCtrl.value = TextEditingValue(
        text: hist.query.query,
        selection: TextSelection.collapsed(offset: hist.query.query.length),
      );
    }

    final childCountByParent = <String, int>{};
    for (final s in status.sessions) {
      if (s.parentSessionId.isNotEmpty) {
        final k = '${s.machineId}|${s.agent}|${s.parentSessionId}';
        childCountByParent[k] = (childCountByParent[k] ?? 0) + 1;
      }
    }

    final roots = status.sessions.where((s) => s.isRoot).map((s) {
      final name = machineMap[s.machineId];
      return name == null ? s : s.copyWith(machineName: name);
    }).toList();

    final confirmTotal =
        roots.where((s) => s.state == SessionState.confirm).length;
    final workingTotal =
        roots.where((s) => s.state == SessionState.working).length;
    final doneTotal = roots.where((s) => s.state == SessionState.done).length;
    final activeTotal = confirmTotal + workingTotal + doneTotal;
    final priorityLiveSessions = status.activeSessions
        .where(
          (s) =>
              s.state == SessionState.confirm ||
              s.state == SessionState.working,
        )
        .toList();

    final agentOptions = buildUsageAgentOptions(
      [
        ...usageAgents,
        for (final s in roots) s.agent,
        for (final h in hist.items) h.agent,
      ],
      mode == _SessionsMode.live
          ? (_agentFilter.isEmpty ? null : _agentFilter)
          : (hist.query.agent.isEmpty ? null : hist.query.agent),
    );

    final modeToggle = SegmentedToggle<_SessionsMode>(
      compact: true,
      value: mode,
      options: [
        (_SessionsMode.history, '全部历史'),
        (
          _SessionsMode.live,
          activeTotal > 0 ? '实时 ($activeTotal)' : '实时',
        ),
      ],
      onChanged: _switchMode,
    );

    List<Widget> buildHistorySection() {
      final hq = hist.query;
      final validHistMachine = machines.any((m) => m.machineId == hq.machineId)
          ? hq.machineId
          : '';
      final activeFilterCount = [
        hq.agent.isNotEmpty,
        validHistMachine.isNotEmpty,
        hq.range != SessionHistoryRange.all || hq.hasCustomDate,
        !hq.rollupSubagents,
      ].where((e) => e).length;

      void updateSort(String nextSort) {
        unawaited(
          ref
              .read(sessionHistoryRepositoryProvider.notifier)
              .setQuery(hq.copyWith(sort: nextSort)),
        );
      }

      return [
        // 实时活跃优先横带（当历史模式下存在待确认/运行中任务时提醒）
        if (priorityLiveSessions.isNotEmpty && !_liveBannerDismissed) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: confirmTotal > 0 ? c.confirmSoft : c.workingSoft,
              borderRadius: BorderRadius.circular(9),
              border: Border.all(
                color: (confirmTotal > 0 ? c.confirm : c.working)
                    .withValues(alpha: 0.35),
              ),
            ),
            child: Row(
              children: [
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    color: confirmTotal > 0 ? c.confirm : c.working,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  confirmTotal > 0
                      ? '$confirmTotal 待确认 · $workingTotal 工作中'
                      : '$workingTotal 个实时会话运行中',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: confirmTotal > 0 ? c.confirm : c.working,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (final s in priorityLiveSessions.take(3)) ...[
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(6),
                              onTap: () => _openSession(context, s),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  color: c.card,
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border.all(color: c.border),
                                ),
                                child: Text(
                                  '${agentDisplayName(s.agent)} · ${s.title}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: c.textPrimary,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                TextButton(
                  onPressed: () => _switchMode(_SessionsMode.live),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: Size.zero,
                  ),
                  child: const Text('实时视图', style: TextStyle(fontSize: 11.5)),
                ),
                IconButton(
                  tooltip: '收起提示',
                  visualDensity: VisualDensity.compact,
                  constraints:
                      const BoxConstraints(minWidth: 26, minHeight: 26),
                  padding: EdgeInsets.zero,
                  onPressed: () => setState(() => _liveBannerDismissed = true),
                  icon: Icon(
                    Icons.close_rounded,
                    size: 14,
                    color: c.textTertiary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
        ],
        // 搜索与筛选工具栏
        DashboardCard(
          padding: const EdgeInsets.all(11),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: SizedBox(
                      height: 36,
                      child: TextField(
                        controller: _histSearchCtrl,
                        onChanged: _onHistorySearchChanged,
                        style: TextStyle(fontSize: 13, color: c.textPrimary),
                        decoration: InputDecoration(
                          hintText: '搜索历史会话标题、项目目录、模型或设备（FTS5 全文检索）…',
                          prefixIcon: Icon(
                            Icons.search_rounded,
                            size: 17,
                            color: c.textTertiary,
                          ),
                          suffixIcon: _histSearchCtrl.text.isEmpty
                              ? null
                              : IconButton(
                                  onPressed: () {
                                    _histSearchCtrl.clear();
                                    unawaited(
                                      ref
                                          .read(
                                            sessionHistoryRepositoryProvider
                                                .notifier,
                                          )
                                          .setQuery(hq.copyWith(query: '')),
                                    );
                                    setState(() {});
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
                  if (!wide) ...[
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      onPressed: () => _showMobileFilterSheet(
                        hq: hq,
                        agentOptions: agentOptions,
                        machines: machines,
                      ),
                      icon: const Icon(Icons.filter_list_rounded, size: 16),
                      label: Text(
                        activeFilterCount > 0
                            ? '筛选($activeFilterCount)'
                            : '筛选',
                        style: const TextStyle(fontSize: 12),
                      ),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 36),
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                      ),
                    ),
                  ] else if (!useTable) ...[
                    const SizedBox(width: 10),
                    SegmentedToggle<String>(
                      compact: true,
                      value: hq.sort,
                      options: const [
                        ('last_at', '最近'),
                        ('real_usage', '消耗'),
                        ('cost', '费用'),
                        ('duration', '耗时'),
                      ],
                      onChanged: updateSort,
                    ),
                  ],
                ],
              ),
              if (wide || hq.hasCustomDate) ...[
                const SizedBox(height: 9),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (hq.hasCustomDate)
                      InputChip(
                        label: Text(
                          '日期: ${hq.customDateLabel ?? '自定义'}',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: c.primary,
                          ),
                        ),
                        backgroundColor: c.primarySoft,
                        side: BorderSide(
                          color: c.primary.withValues(alpha: 0.4),
                        ),
                        deleteIconColor: c.primary,
                        visualDensity: VisualDensity.compact,
                        onDeleted: () => unawaited(
                          ref
                              .read(sessionHistoryRepositoryProvider.notifier)
                              .setQuery(hq.copyWith(clearCustomDate: true)),
                        ),
                      ),
                    if (wide) ...[
                      for (final r in SessionHistoryRange.values)
                        FilterPill(
                          label: _historyRangeLabel(r),
                          selected: !hq.hasCustomDate && hq.range == r,
                          onTap: () => unawaited(
                            ref
                                .read(sessionHistoryRepositoryProvider.notifier)
                                .setQuery(
                                  hq.copyWith(
                                    range: r,
                                    clearCustomDate: true,
                                  ),
                                ),
                          ),
                        ),
                      const SizedBox(width: 2),
                      _CompactDropdown<String>(
                        label: '渠道',
                        value: hq.agent,
                        items: [
                          const ('', '全部渠道'),
                          for (final a in agentOptions)
                            (a, agentDisplayName(a)),
                        ],
                        onChanged: (v) => unawaited(
                          ref
                              .read(sessionHistoryRepositoryProvider.notifier)
                              .setQuery(hq.copyWith(agent: v)),
                        ),
                      ),
                      _CompactDropdown<String>(
                        label: '设备',
                        value: validHistMachine,
                        items: [
                          const ('', '全部设备'),
                          for (final m in machines)
                            (m.machineId, m.machineName),
                        ],
                        onChanged: (v) => unawaited(
                          ref
                              .read(sessionHistoryRepositoryProvider.notifier)
                              .setQuery(hq.copyWith(machineId: v)),
                        ),
                      ),
                      FilterPill(
                        label: hq.rollupSubagents ? '主子合并' : '含独立子代理',
                        selected: hq.rollupSubagents,
                        onTap: () => unawaited(
                          ref
                              .read(sessionHistoryRepositoryProvider.notifier)
                              .setQuery(
                                hq.copyWith(
                                  rollupSubagents: !hq.rollupSubagents,
                                ),
                              ),
                        ),
                      ),
                      if (activeFilterCount > 0 || hq.query.isNotEmpty)
                        TextButton(
                          onPressed: () {
                            _histSearchCtrl.clear();
                            unawaited(
                              ref
                                  .read(
                                    sessionHistoryRepositoryProvider.notifier,
                                  )
                                  .setQuery(const SessionHistoryQueryState()),
                            );
                          },
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            minimumSize: Size.zero,
                          ),
                          child: Text(
                            '清空条件',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: c.textSecondary,
                            ),
                          ),
                        ),
                    ],
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),
        if (hist.loading && hist.items.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 48),
            child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
          )
        else if (hist.error != null && hist.items.isEmpty)
          DashboardCard(
            child: EmptyState(
              icon: Icons.error_outline_rounded,
              title: '历史会话加载失败',
              subtitle: hist.error!,
            ),
          )
        else if (hist.items.isEmpty)
          DashboardCard(
            child: EmptyState(
              icon: hq.query.isNotEmpty || activeFilterCount > 0
                  ? Icons.search_off_rounded
                  : Icons.history_rounded,
              title: hq.query.isNotEmpty || activeFilterCount > 0
                  ? '没有匹配的历史会话'
                  : '还没有历史会话记录',
              subtitle: hq.query.isNotEmpty || activeFilterCount > 0
                  ? '试试调整关键词、时间范围或渠道筛选'
                  : '监测端同步本地代理日志后会自动汇总到这里',
            ),
          )
        else if (useTable) ...[
          // 桌面高密度可排序数据表
          Container(
            decoration: BoxDecoration(
              color: c.card,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: c.border),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // 表头（点击指标列可直接切换排序）
                Container(
                  height: 36,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  decoration: BoxDecoration(
                    color: c.surfaceSubtle,
                    border: Border(bottom: BorderSide(color: c.border)),
                  ),
                  child: Row(
                    children: [
                      const SizedBox(
                        width: 120,
                        child: _TableHeaderCell(label: '渠道'),
                      ),
                      const Expanded(
                        flex: 5,
                        child: _TableHeaderCell(label: '会话标题与工作目录'),
                      ),
                      const SizedBox(width: 8),
                      const SizedBox(
                        width: 108,
                        child: _TableHeaderCell(label: '设备'),
                      ),
                      const SizedBox(width: 8),
                      const SizedBox(
                        width: 136,
                        child: _TableHeaderCell(label: '模型'),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 68,
                        child: _TableHeaderCell(
                          label: '耗时',
                          alignEnd: true,
                          sorted: hq.sort == 'duration',
                          onTap: () => updateSort('duration'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 82,
                        child: _TableHeaderCell(
                          label: '消耗',
                          alignEnd: true,
                          sorted: hq.sort == 'real_usage',
                          onTap: () => updateSort('real_usage'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 72,
                        child: _TableHeaderCell(
                          label: '费用',
                          alignEnd: true,
                          sorted: hq.sort == 'cost',
                          onTap: () => updateSort('cost'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 82,
                        child: _TableHeaderCell(
                          label: '最近活跃',
                          alignEnd: true,
                          sorted: hq.sort == 'last_at',
                          onTap: () => updateSort('last_at'),
                        ),
                      ),
                    ],
                  ),
                ),
                for (var i = 0; i < hist.items.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: c.divider),
                  _HistoryTableRow(
                    item: hist.items[i],
                    onTap: () => _openSessionById(
                      context,
                      machineId: hist.items[i].machineId,
                      agent: hist.items[i].agent,
                      sessionId: hist.items[i].sessionId,
                      title: hist.items[i].title.isNotEmpty
                          ? hist.items[i].title
                          : hist.items[i].sessionId,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ] else ...[
          // 手机 / 窄窗紧凑卡片
          for (var i = 0; i < hist.items.length; i++) ...[
            if (i > 0) const SizedBox(height: 8),
            _CompactHistoryCard(
              item: hist.items[i],
              onTap: () => _openSessionById(
                context,
                machineId: hist.items[i].machineId,
                agent: hist.items[i].agent,
                sessionId: hist.items[i].sessionId,
                title: hist.items[i].title.isNotEmpty
                    ? hist.items[i].title
                    : hist.items[i].sessionId,
              ),
            ),
          ],
        ],
        if (hist.items.isNotEmpty) ...[
          const SizedBox(height: 12),
          Center(
            child: hist.loadingMore
                ? const Padding(
                    padding: EdgeInsets.all(8),
                    child: SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                : hist.hasMore
                    ? OutlinedButton(
                        onPressed: () => unawaited(
                          ref
                              .read(sessionHistoryRepositoryProvider.notifier)
                              .loadMore(),
                        ),
                        child: Text(
                          '加载更多（已显示 ${hist.items.length} / ${hist.total}）',
                          style: const TextStyle(fontSize: 12),
                        ),
                      )
                    : Text(
                        '已加载全部 ${hist.total} 条历史会话 · 仅统计用量，不采集对话正文',
                        style: TextStyle(fontSize: 11, color: c.textTertiary),
                      ),
          ),
        ],
      ];
    }

    List<Widget> buildLiveSection() {
      final q = _liveQuery.trim().toLowerCase();
      final filtered = roots.where((s) {
        if (!_includeIdle && !s.state.isActive) return false;
        final matchState = switch (_statusFilter) {
          _SessionStatusFilter.all => true,
          _SessionStatusFilter.confirm => s.state == SessionState.confirm,
          _SessionStatusFilter.working => s.state == SessionState.working,
          _SessionStatusFilter.done => s.state == SessionState.done,
        };
        if (!matchState) return false;
        if (_agentFilter.isNotEmpty &&
            s.agent.toLowerCase() != _agentFilter.toLowerCase()) {
          return false;
        }
        if (_machineFilter.isNotEmpty && s.machineId != _machineFilter) {
          return false;
        }
        if (q.isNotEmpty) {
          final hay =
              '${s.title} ${s.cwd} ${s.displayName} ${s.machineName ?? ''} ${s.agent}'
                  .toLowerCase();
          if (!hay.contains(q)) return false;
        }
        return true;
      }).toList();

      filtered.sort((a, b) {
        switch (_liveSort) {
          case _SessionSort.updated:
            final r = a.state.sortRank.compareTo(b.state.sortRank);
            if (r != 0) return r;
            return (b.updatedAt ?? DateTime(0))
                .compareTo(a.updatedAt ?? DateTime(0));
          case _SessionSort.usage:
            final u = (b.realUsage ?? 0).compareTo(a.realUsage ?? 0);
            if (u != 0) return u;
            return (b.updatedAt ?? DateTime(0))
                .compareTo(a.updatedAt ?? DateTime(0));
          case _SessionSort.duration:
            final aDur = a.startedAt == null
                ? -1
                : DateTime.now().difference(a.startedAt!).inSeconds;
            final bDur = b.startedAt == null
                ? -1
                : DateTime.now().difference(b.startedAt!).inSeconds;
            return bDur.compareTo(aDur);
        }
      });

      final validMachineFilter =
          machines.any((m) => m.machineId == _machineFilter)
              ? _machineFilter
              : '';

      return [
        DashboardCard(
          padding: const EdgeInsets.all(11),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: SizedBox(
                      height: 36,
                      child: TextField(
                        controller: _liveSearchCtrl,
                        onChanged: (v) => setState(() => _liveQuery = v),
                        style: TextStyle(fontSize: 13, color: c.textPrimary),
                        decoration: InputDecoration(
                          hintText: '筛选实时活跃会话…',
                          prefixIcon: Icon(
                            Icons.search_rounded,
                            size: 17,
                            color: c.textTertiary,
                          ),
                          suffixIcon: _liveQuery.isEmpty
                              ? null
                              : IconButton(
                                  onPressed: () {
                                    _liveSearchCtrl.clear();
                                    setState(() => _liveQuery = '');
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
                  if (wide) ...[
                    const SizedBox(width: 10),
                    SegmentedToggle<_SessionSort>(
                      compact: true,
                      value: _liveSort,
                      options: const [
                        (_SessionSort.updated, '紧急度'),
                        (_SessionSort.usage, '消耗'),
                        (_SessionSort.duration, '时长'),
                      ],
                      onChanged: (v) => setState(() => _liveSort = v),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 9),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilterPill(
                    label: '全部',
                    count: activeTotal,
                    selected: _statusFilter == _SessionStatusFilter.all,
                    onTap: () =>
                        setState(() => _statusFilter = _SessionStatusFilter.all),
                  ),
                  FilterPill(
                    label: '需确认',
                    count: confirmTotal,
                    dotColor: c.confirm,
                    selected: _statusFilter == _SessionStatusFilter.confirm,
                    onTap: () => setState(
                      () => _statusFilter = _SessionStatusFilter.confirm,
                    ),
                  ),
                  FilterPill(
                    label: '工作中',
                    count: workingTotal,
                    dotColor: c.working,
                    selected: _statusFilter == _SessionStatusFilter.working,
                    onTap: () => setState(
                      () => _statusFilter = _SessionStatusFilter.working,
                    ),
                  ),
                  FilterPill(
                    label: '已完成',
                    count: doneTotal,
                    dotColor: c.done,
                    selected: _statusFilter == _SessionStatusFilter.done,
                    onTap: () => setState(
                      () => _statusFilter = _SessionStatusFilter.done,
                    ),
                  ),
                  const SizedBox(width: 2),
                  _CompactDropdown<String>(
                    label: '渠道',
                    value: _agentFilter,
                    items: [
                      const ('', '全部渠道'),
                      for (final a in agentOptions) (a, agentDisplayName(a)),
                    ],
                    onChanged: (v) => setState(() => _agentFilter = v),
                  ),
                  _CompactDropdown<String>(
                    label: '设备',
                    value: validMachineFilter,
                    items: [
                      const ('', '全部设备'),
                      for (final m in machines) (m.machineId, m.machineName),
                    ],
                    onChanged: (v) => setState(() => _machineFilter = v),
                  ),
                  FilterPill(
                    label: '含空闲',
                    selected: _includeIdle,
                    onTap: () => setState(() => _includeIdle = !_includeIdle),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        if (filtered.isEmpty)
          DashboardCard(
            child: EmptyState(
              icon: _liveQuery.isNotEmpty
                  ? Icons.search_off_rounded
                  : Icons.bolt_outlined,
              title: _liveQuery.isNotEmpty ? '没有匹配的实时会话' : '当前没有活跃的实时会话',
              subtitle: _liveQuery.isNotEmpty
                  ? '试试更换关键词或清除筛选条件'
                  : '如需查看所有 26 渠道的历史统计记录，可切换至「全部历史」',
              action: TextButton(
                onPressed: () => _switchMode(_SessionsMode.history),
                child: const Text('查看全部历史会话 →'),
              ),
            ),
          )
        else
          LayoutBuilder(
            builder: (context, constraints) {
              final cols = constraints.maxWidth >= 1080
                  ? 3
                  : (constraints.maxWidth >= 680 ? 2 : 1);
              if (cols == 1) {
                return Column(
                  children: [
                    for (var i = 0; i < filtered.length; i++) ...[
                      if (i > 0) const SizedBox(height: 8),
                      SessionCard(
                        session: filtered[i],
                        subagentCount: childCountByParent[
                                '${filtered[i].machineId}|${filtered[i].agent}|${filtered[i].sessionId}'] ??
                            0,
                        onTap: () => _openSession(context, filtered[i]),
                      ),
                    ],
                  ],
                );
              }
              final rows = <Widget>[];
              for (var i = 0; i < filtered.length; i += cols) {
                if (i > 0) rows.add(const SizedBox(height: 10));
                rows.add(
                  IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var col = 0; col < cols; col++) ...[
                          if (col > 0) const SizedBox(width: 10),
                          Expanded(
                            child: i + col < filtered.length
                                ? SessionCard(
                                    session: filtered[i + col],
                                    subagentCount: childCountByParent[
                                            '${filtered[i + col].machineId}|${filtered[i + col].agent}|${filtered[i + col].sessionId}'] ??
                                        0,
                                    onTap: () =>
                                        _openSession(context, filtered[i + col]),
                                  )
                                : const SizedBox.shrink(),
                          ),
                        ],
                      ],
                    ),
                  ),
                );
              }
              return Column(children: rows);
            },
          ),
      ];
    }

    final list = ListView(
      controller: _scrollCtrl,
      physics: const AlwaysScrollableScrollPhysics(
        parent: BouncingScrollPhysics(),
      ),
      padding: EdgeInsets.fromLTRB(
        wide ? 22 : 14,
        wide ? 16 : 10,
        wide ? 22 : 14,
        28,
      ),
      children: [
        PageTopBar(
          title: '会话',
          subtitle: mode == _SessionsMode.history
              ? '共 ${hist.total} 条全量历史 · 点击列头排序，点击行打开详情抽屉'
              : '$activeTotal 个实时活跃 · $confirmTotal 待确认 · $workingTotal 工作中',
          connected: status.connected,
          loading: mode == _SessionsMode.history ? hist.loading : status.loading,
          trailing: wide ? modeToggle : null,
          onRefresh: () {
            if (mode == _SessionsMode.history) {
              unawaited(
                ref.read(sessionHistoryRepositoryProvider.notifier).refresh(),
              );
            } else {
              unawaited(ref.read(statusRepositoryProvider.notifier).refresh());
            }
          },
        ),
        if (!wide) ...[
          const SizedBox(height: 10),
          Align(alignment: Alignment.centerLeft, child: modeToggle),
        ],
        const SizedBox(height: 12),
        if (mode == _SessionsMode.history)
          ...buildHistorySection()
        else
          ...buildLiveSection(),
      ],
    );

    final body = wide
        ? Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1400),
              child: list,
            ),
          )
        : RefreshIndicator(
            color: c.primary,
            onRefresh: () async {
              if (mode == _SessionsMode.history) {
                await ref
                    .read(sessionHistoryRepositoryProvider.notifier)
                    .refresh();
              } else {
                await ref.read(statusRepositoryProvider.notifier).refresh();
              }
            },
            child: list,
          );

    return Scaffold(
      backgroundColor: c.scaffold,
      body: SafeArea(bottom: false, child: body),
    );
  }
}

class _TableHeaderCell extends StatelessWidget {
  const _TableHeaderCell({
    required this.label,
    this.alignEnd = false,
    this.sorted = false,
    this.onTap,
  });

  final String label;
  final bool alignEnd;
  final bool sorted;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final content = Row(
      mainAxisAlignment:
          alignEnd ? MainAxisAlignment.end : MainAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: sorted ? FontWeight.w700 : FontWeight.w600,
            color: sorted ? c.primary : c.textTertiary,
          ),
        ),
        if (sorted) ...[
          const SizedBox(width: 2),
          Icon(Icons.arrow_downward_rounded, size: 12, color: c.primary),
        ],
      ],
    );
    if (onTap == null) return content;
    return InkWell(
      borderRadius: BorderRadius.circular(4),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: content,
      ),
    );
  }
}

class _HistoryTableRow extends StatelessWidget {
  const _HistoryTableRow({
    required this.item,
    required this.onTap,
  });

  final SessionHistoryItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final title = item.title.trim().isNotEmpty ? item.title.trim() : item.sessionId;
    final modelText = item.models.isEmpty
        ? '—'
        : (item.models.length == 1
            ? item.models.first
            : '${item.models.first} +${item.models.length - 1}');

    return Material(
      color: Colors.transparent,
      child: InkWell(
        hoverColor: c.surfaceHover.withValues(alpha: 0.55),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          child: Row(
            children: [
              SizedBox(
                width: 120,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: AgentBadge(agent: item.agent, compact: true),
                ),
              ),
              Expanded(
                flex: 5,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: c.textPrimary,
                            ),
                          ),
                        ),
                        if (item.subagentCount > 0) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 1.5,
                            ),
                            decoration: BoxDecoration(
                              color: c.primarySoft,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              '+${item.subagentCount} 子代理',
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w700,
                                color: c.primary,
                                fontFeatures: kTabularFigures,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    if (item.cwd.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        item.cwd,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          fontFamily: 'monospace',
                          color: c.textTertiary,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 108,
                child: Text(
                  item.machineName.isNotEmpty
                      ? item.machineName
                      : item.machineId,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: c.textSecondary),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 136,
                child: Text(
                  modelText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    fontFamily: 'monospace',
                    color: c.textSecondary,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 68,
                child: Text(
                  formatDurationSeconds(item.durationSec),
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 12,
                    color: c.textSecondary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 82,
                child: Text(
                  formatTokens(item.metrics.realUsage, empty: '0'),
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: c.textPrimary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 72,
                child: Text(
                  formatUsd(
                    item.metrics.estimatedCostUsd,
                    priced: item.metrics.priced,
                  ),
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.textSecondary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 82,
                child: Text(
                  formatRelativeTime(item.lastAt, empty: '—'),
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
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

class _CompactHistoryCard extends StatelessWidget {
  const _CompactHistoryCard({
    required this.item,
    required this.onTap,
  });

  final SessionHistoryItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final title = item.title.trim().isNotEmpty ? item.title.trim() : item.sessionId;
    final accent = c.agentColor(item.agent);

    return Material(
      color: c.card,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: c.border),
          ),
          clipBehavior: Clip.antiAlias,
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(width: 3, color: accent),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            AgentBadge(agent: item.agent, compact: true),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                item.machineName.isNotEmpty
                                    ? item.machineName
                                    : item.machineId,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: c.textSecondary,
                                ),
                              ),
                            ),
                            Text(
                              formatRelativeTime(item.lastAt, empty: '—'),
                              style: TextStyle(
                                fontSize: 11,
                                color: c.textTertiary,
                                fontFeatures: kTabularFigures,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: c.textPrimary,
                          ),
                        ),
                        if (item.cwd.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            item.cwd,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              fontFamily: 'monospace',
                              color: c.textTertiary,
                            ),
                          ),
                        ],
                        const SizedBox(height: 7),
                        Row(
                          children: [
                            Text(
                              formatTokens(item.metrics.realUsage, empty: '0'),
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: c.textPrimary,
                                fontFeatures: kTabularFigures,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              formatUsd(
                                item.metrics.estimatedCostUsd,
                                priced: item.metrics.priced,
                              ),
                              style: TextStyle(
                                fontSize: 11.5,
                                color: c.textSecondary,
                                fontFeatures: kTabularFigures,
                              ),
                            ),
                            if (item.durationSec > 0) ...[
                              const SizedBox(width: 8),
                              Text(
                                formatDurationSeconds(item.durationSec),
                                style: TextStyle(
                                  fontSize: 11,
                                  color: c.textTertiary,
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                            ],
                            if (item.subagentCount > 0) ...[
                              const SizedBox(width: 8),
                              Text(
                                '+${item.subagentCount} 子代理',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: c.primary,
                                ),
                              ),
                            ],
                            const Spacer(),
                            Icon(
                              Icons.chevron_right_rounded,
                              size: 16,
                              color: c.textTertiary,
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CompactDropdown<T> extends StatelessWidget {
  const _CompactDropdown({
    required this.label,
    required this.value,
    required this.items,
    required this.onChanged,
  });

  final String label;
  final T value;
  final List<(T, String)> items;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    var currentLabel = label;
    for (final (v, text) in items) {
      if (v == value) {
        currentLabel = text;
        break;
      }
    }
    final active = value != '' && value != null;
    return PopupMenuButton<T>(
      initialValue: value,
      onSelected: onChanged,
      itemBuilder: (_) => [
        for (final (v, text) in items)
          PopupMenuItem<T>(
            value: v,
            height: 34,
            child: Text(
              text,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: v == value ? FontWeight.w700 : FontWeight.w500,
                color: v == value ? c.primary : c.textPrimary,
              ),
            ),
          ),
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5.5),
        decoration: BoxDecoration(
          color: active ? c.primarySoft : c.surfaceSubtle,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: active ? c.primary.withValues(alpha: 0.45) : c.border,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 108),
              child: Text(
                currentLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: active ? c.primary : c.textSecondary,
                ),
              ),
            ),
            const SizedBox(width: 2),
            Icon(
              Icons.expand_more_rounded,
              size: 14,
              color: active ? c.primary : c.textTertiary,
            ),
          ],
        ),
      ),
    );
  }
}
