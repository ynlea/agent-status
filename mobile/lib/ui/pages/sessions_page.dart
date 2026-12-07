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
import '../widgets/common/glass_surface.dart';
import '../widgets/common/liquid_nav_bar.dart';
import '../widgets/common/model_icon.dart';
import '../widgets/common/skeleton.dart';
import '../widgets/empty_state.dart';
import '../widgets/session_card.dart';
import 'session_detail_page.dart';

enum _SessionStatusFilter { all, confirm, working, done }

enum _SessionSort { updated, usage, duration }

String _shortDirName(String raw) {
  final norm = raw.trim().replaceAll('\\', '/');
  if (norm.isEmpty) return '';
  final parts = norm.split('/').where((e) => e.isNotEmpty).toList();
  if (parts.isEmpty) return norm;
  if (parts.length >= 2 && parts.last.length < 4) {
    return '${parts[parts.length - 2]}/${parts.last}';
  }
  return parts.last;
}

/// 实时会话主页面（实时优先）：
/// - 默认展示当前活跃会话（按紧急度排序）
/// - 顶栏清晰放置「历史」入口点进独立历史列表页
/// - 无活跃会话时展示克制空态，并在下方顺带列出最近 3 条历史方便一键回看
class SessionsPage extends ConsumerStatefulWidget {
  const SessionsPage({super.key});

  @override
  ConsumerState<SessionsPage> createState() => _SessionsPageState();
}

class _SessionsPageState extends ConsumerState<SessionsPage> {
  final _searchCtrl = TextEditingController();
  String _query = '';
  _SessionStatusFilter _statusFilter = _SessionStatusFilter.all;
  String _agentFilter = '';
  String _machineFilter = '';
  bool _includeIdle = false;
  _SessionSort _sort = _SessionSort.updated;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(
        ref.read(sessionHistoryRepositoryProvider.notifier).ensureLoaded(),
      );
    });
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  void _openHistoryPage() {
    if (isWideLayout(context)) {
      context.go('/sessions/history');
    } else {
      context.push('/history');
    }
  }

  void _openSessionById({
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

  void _openSession(Session s) {
    _openSessionById(
      machineId: s.machineId,
      agent: s.agent,
      sessionId: s.sessionId,
      title: s.title,
    );
  }

  Future<void> _showLiveFilterSheet({
    required List<String> agentOptions,
    required List<Machine> machines,
  }) async {
    var agent = _agentFilter;
    var machineId = _machineFilter;
    var sort = _sort;
    var includeIdle = _includeIdle;

    await showQingyaAdaptiveSheet<void>(
      context: context,
      desktopMaxWidth: 460,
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
                        '筛选实时会话',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                      const Spacer(),
                      TextButton(
                        onPressed: () => setModalState(() {
                          agent = '';
                          machineId = '';
                          sort = _SessionSort.updated;
                          includeIdle = false;
                        }),
                        child: const Text('重置'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Text(
                    '排序',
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
                      for (final (s, lbl) in const [
                        (_SessionSort.updated, '紧急度'),
                        (_SessionSort.usage, '消耗'),
                        (_SessionSort.duration, '时长'),
                      ])
                        FilterPill(
                          label: lbl,
                          selected: sort == s,
                          onTap: () => setModalState(() => sort = s),
                        ),
                    ],
                  ),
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
                          selected: agent.isEmpty,
                          onTap: () => setModalState(() => agent = ''),
                        ),
                        for (final a in agentOptions)
                          FilterPill(
                            label: agentDisplayName(a),
                            selected: agent == a,
                            agent: a,
                            dotColor: c.agentColor(a),
                            onTap: () => setModalState(() => agent = a),
                          ),
                      ],
                    ),
                  ],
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
                  const SizedBox(height: 12),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text(
                      '包含空闲会话',
                      style: TextStyle(fontSize: 14),
                    ),
                    value: includeIdle,
                    onChanged: (v) => setModalState(() => includeIdle = v),
                  ),
                  const SizedBox(height: 14),
                  FilledButton(
                    onPressed: () {
                      Navigator.of(ctx).pop();
                      setState(() {
                        _agentFilter = agent;
                        _machineFilter = machineId;
                        _sort = sort;
                        _includeIdle = includeIdle;
                      });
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
    final c = context.qingya;
    final wide = isWideLayout(context);

    final status = ref.watch(statusRepositoryProvider);
    final hist = ref.watch(sessionHistoryRepositoryProvider);
    final machines = status.machines;
    final machineMap = {for (final m in machines) m.machineId: m.machineName};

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

    final agentOptions = buildUsageAgentOptions(
      [for (final s in roots) s.agent],
      _agentFilter.isEmpty ? null : _agentFilter,
    );

    final q = _query.trim().toLowerCase();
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
      switch (_sort) {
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

    final extraFilterCount = [
      _agentFilter.isNotEmpty,
      _machineFilter.isNotEmpty,
      _includeIdle,
      _sort != _SessionSort.updated,
    ].where((e) => e).length;

    final hasAnyFilter = extraFilterCount > 0 ||
        _statusFilter != _SessionStatusFilter.all ||
        q.isNotEmpty;

    final recentHistory = hist.items.take(3).toList();

    final listContent = ListView(
      physics: const AlwaysScrollableScrollPhysics(
        parent: BouncingScrollPhysics(),
      ),
      padding: EdgeInsets.fromLTRB(
        wide ? 24 : 16,
        16,
        wide ? 24 : 16,
        wide ? 32 : kFloatingDockClearance,
      ),
      children: [
        QingyaDisconnectBanner(
          connected: status.connected,
          error: status.error,
          onRetry: () =>
              unawaited(ref.read(statusRepositoryProvider.notifier).refresh()),
        ),
        // 仅在有活跃会话或开启了筛选时展示精简筛选栏，保持空态画面极致干净
        if (activeTotal > 0 || hasAnyFilter) ...[
          if (wide) ...[
            Row(
              children: [
                Expanded(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 360),
                    child: SizedBox(
                      height: 38,
                      child: TextField(
                        controller: _searchCtrl,
                        onChanged: (v) => setState(() => _query = v),
                        style: TextStyle(fontSize: 13.5, color: c.textPrimary),
                        decoration: InputDecoration(
                          hintText: '搜索实时会话',
                          prefixIcon: Icon(
                            Icons.search_rounded,
                            size: 18,
                            color: c.textTertiary,
                          ),
                          suffixIcon: _query.isEmpty
                              ? null
                              : IconButton(
                                  onPressed: () {
                                    _searchCtrl.clear();
                                    setState(() => _query = '');
                                  },
                                  icon: Icon(
                                    Icons.close_rounded,
                                    size: 16,
                                    color: c.textTertiary,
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
                ),
                const SizedBox(width: 12),
                SegmentedToggle<_SessionSort>(
                  compact: true,
                  value: _sort,
                  options: const [
                    (_SessionSort.updated, '紧急度'),
                    (_SessionSort.usage, '消耗'),
                    (_SessionSort.duration, '时长'),
                  ],
                  onChanged: (v) => setState(() => _sort = v),
                ),
                const SizedBox(width: 10),
                QingyaHeaderIconButton(
                  icon: Icons.filter_list_rounded,
                  tooltip: '更多筛选',
                  badgeDot: extraFilterCount > 0,
                  badgeColor: c.primary,
                  onTap: () => _showLiveFilterSheet(
                    agentOptions: agentOptions,
                    machines: machines,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
          ],
          // 状态快筛胶囊条（手机单行顺滑横滑）
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                FilterPill(
                  label: '全部',
                  count: activeTotal,
                  selected: _statusFilter == _SessionStatusFilter.all,
                  onTap: () => setState(
                    () => _statusFilter = _SessionStatusFilter.all,
                  ),
                ),
                const SizedBox(width: 8),
                FilterPill(
                  label: '需确认',
                  count: confirmTotal,
                  dotColor: c.confirm,
                  selected: _statusFilter == _SessionStatusFilter.confirm,
                  onTap: () => setState(
                    () => _statusFilter = _SessionStatusFilter.confirm,
                  ),
                ),
                const SizedBox(width: 8),
                FilterPill(
                  label: '工作中',
                  count: workingTotal,
                  dotColor: c.working,
                  selected: _statusFilter == _SessionStatusFilter.working,
                  onTap: () => setState(
                    () => _statusFilter = _SessionStatusFilter.working,
                  ),
                ),
                const SizedBox(width: 8),
                FilterPill(
                  label: '已完成',
                  count: doneTotal,
                  dotColor: c.done,
                  selected: _statusFilter == _SessionStatusFilter.done,
                  onTap: () => setState(
                    () => _statusFilter = _SessionStatusFilter.done,
                  ),
                ),
                if (!wide) ...[
                  const SizedBox(width: 8),
                  FilterPill(
                    label: extraFilterCount > 0
                        ? '筛选 ($extraFilterCount)'
                        : '筛选',
                    selected: extraFilterCount > 0,
                    onTap: () => _showLiveFilterSheet(
                      agentOptions: agentOptions,
                      machines: machines,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 16),
        ],
        if (filtered.isEmpty) ...[
          DashboardCard(
            child: EmptyState(
              icon: hasAnyFilter
                  ? Icons.search_off_rounded
                  : Icons.bolt_outlined,
              title: hasAnyFilter ? '没有匹配的实时会话' : '当前没有活跃会话',
              subtitle: hasAnyFilter ? '调整筛选条件后重新查看' : '新的运行中任务会第一时间出现在这里',
              action: hasAnyFilter
                  ? TextButton(
                      onPressed: () {
                        _searchCtrl.clear();
                        setState(() {
                          _query = '';
                          _statusFilter = _SessionStatusFilter.all;
                          _agentFilter = '';
                          _machineFilter = '';
                          _includeIdle = false;
                          _sort = _SessionSort.updated;
                        });
                      },
                      child: const Text('清除筛选'),
                    )
                  : OutlinedButton.icon(
                      onPressed: _openHistoryPage,
                      icon: const Icon(Icons.history_rounded, size: 16),
                      label: const Text('查看历史会话'),
                    ),
            ),
          ),
          // 无活跃会话时顺带列出最近 3 条历史方便一键回看
          if (!hasAnyFilter && recentHistory.isNotEmpty) ...[
            const SizedBox(height: 22),
            Row(
              children: [
                Text(
                  '最近历史',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: c.textSecondary,
                  ),
                ),
                const Spacer(),
                TextButton(
                  onPressed: _openHistoryPage,
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: const Text('全部 ›'),
                ),
              ],
            ),
            const SizedBox(height: 10),
            for (var i = 0; i < recentHistory.length; i++) ...[
              if (i > 0) const SizedBox(height: 10),
              _HistorySessionCard(
                item: recentHistory[i],
                onTap: () => _openSessionById(
                  machineId: recentHistory[i].machineId,
                  agent: recentHistory[i].agent,
                  sessionId: recentHistory[i].sessionId,
                  title: recentHistory[i].title.isNotEmpty
                      ? recentHistory[i].title
                      : recentHistory[i].sessionId,
                ),
              ),
            ],
          ],
        ] else
          LayoutBuilder(
            builder: (context, constraints) {
              final cols = constraints.maxWidth >= 1160
                  ? 3
                  : (constraints.maxWidth >= 700 ? 2 : 1);
              if (cols == 1) {
                return Column(
                  children: [
                    for (var i = 0; i < filtered.length; i++) ...[
                      if (i > 0) const SizedBox(height: 12),
                      SessionCard(
                        session: filtered[i],
                        subagentCount: childCountByParent[
                                '${filtered[i].machineId}|${filtered[i].agent}|${filtered[i].sessionId}'] ??
                            0,
                        onTap: () => _openSession(filtered[i]),
                      ),
                    ],
                  ],
                );
              }
              final rows = <Widget>[];
              for (var i = 0; i < filtered.length; i += cols) {
                if (i > 0) rows.add(const SizedBox(height: 14));
                rows.add(
                  SizedBox(
                    height: 184,
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var col = 0; col < cols; col++) ...[
                          if (col > 0) const SizedBox(width: 14),
                          Expanded(
                            child: i + col < filtered.length
                                ? SessionCard(
                                    session: filtered[i + col],
                                    subagentCount: childCountByParent[
                                            '${filtered[i + col].machineId}|${filtered[i + col].agent}|${filtered[i + col].sessionId}'] ??
                                        0,
                                    onTap: () =>
                                        _openSession(filtered[i + col]),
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
      ],
    );

    final scrollBody = wide
        ? Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1360),
              child: listContent,
            ),
          )
        : QingyaRefreshIndicator(
            onRefresh: () =>
                ref.read(statusRepositoryProvider.notifier).refresh(),
            child: listContent,
          );

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: '会话',
            showMobileSettings: true,
            actions: [
              if (wide)
                QingyaHeaderActionPill(
                  label: '历史',
                  icon: Icons.history_rounded,
                  onTap: _openHistoryPage,
                )
              else
                QingyaHeaderIconButton(
                  icon: Icons.history_rounded,
                  tooltip: '历史会话',
                  onTap: _openHistoryPage,
                ),
              if (wide)
                QingyaHeaderIconButton(
                  icon: Icons.refresh_rounded,
                  tooltip: '刷新',
                  loading: status.loading,
                  onTap: () => unawaited(
                    ref.read(statusRepositoryProvider.notifier).refresh(),
                  ),
                ),
            ],
          ),
          Expanded(child: scrollBody),
        ],
      ),
    );
  }
}

/// 独立历史会话列表页（从会话页右上角「历史」或用量/渠道下钻进入）。
class SessionHistoryListPage extends ConsumerStatefulWidget {
  const SessionHistoryListPage({super.key});

  @override
  ConsumerState<SessionHistoryListPage> createState() =>
      _SessionHistoryListPageState();
}

class _SessionHistoryListPageState
    extends ConsumerState<SessionHistoryListPage> {
  final _searchCtrl = TextEditingController();
  final _scrollCtrl = ScrollController();
  Timer? _searchDebounce;

  @override
  void initState() {
    super.initState();
    _scrollCtrl.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final q = ref.read(sessionHistoryRepositoryProvider).query.query;
      if (q.isNotEmpty && _searchCtrl.text != q) {
        _searchCtrl.text = q;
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
    _searchCtrl.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scrollCtrl.hasClients) return;
    final pos = _scrollCtrl.position;
    if (pos.pixels >= pos.maxScrollExtent - 260) {
      unawaited(ref.read(sessionHistoryRepositoryProvider.notifier).loadMore());
    }
  }

  void _onSearchChanged(String raw) {
    setState(() {});
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 240), () {
      if (!mounted) return;
      final cur = ref.read(sessionHistoryRepositoryProvider).query;
      unawaited(
        ref
            .read(sessionHistoryRepositoryProvider.notifier)
            .setQuery(cur.copyWith(query: raw)),
      );
    });
  }

  String _rangeLabel(SessionHistoryRange r) => switch (r) {
        SessionHistoryRange.all => '全部时间',
        SessionHistoryRange.today => '今天',
        SessionHistoryRange.day7 => '近 7 天',
        SessionHistoryRange.day30 => '近 30 天',
      };

  void _openSession(SessionHistoryItem item) {
    final title =
        item.title.trim().isNotEmpty ? item.title.trim() : item.sessionId;
    if (isWideLayout(context)) {
      unawaited(
        showQingyaDetailDrawer(
          context,
          title: title,
          child: SessionDetailPage(
            machineId: item.machineId,
            agent: item.agent,
            sessionId: item.sessionId,
            embedded: true,
          ),
        ),
      );
    } else {
      context.push(
        '/sessions/${Uri.encodeComponent(item.machineId)}/${Uri.encodeComponent(item.agent)}/${Uri.encodeComponent(item.sessionId)}',
      );
    }
  }

  Future<void> _showFilterSheet({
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
                        '筛选历史会话',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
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
                  const SizedBox(height: 14),
                  Text(
                    '时间',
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
                      for (final r in SessionHistoryRange.values)
                        FilterPill(
                          label: _rangeLabel(r),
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
                  const SizedBox(height: 16),
                  Text(
                    '排序',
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
                      for (final (k, lbl) in const [
                        ('last_at', '最近活跃'),
                        ('real_usage', '按消耗'),
                        ('cost', '按费用'),
                        ('duration', '按耗时'),
                        ('tps', '按速度'),
                      ])
                        FilterPill(
                          label: lbl,
                          selected: sort == k,
                          onTap: () => setModalState(() => sort = k),
                        ),
                    ],
                  ),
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
                        selected: agent.isEmpty,
                        onTap: () => setModalState(() => agent = ''),
                      ),
                      for (final a in agentOptions)
                        FilterPill(
                          label: agentDisplayName(a),
                          selected: agent == a,
                          agent: a,
                          dotColor: c.agentColor(a),
                          onTap: () => setModalState(() => agent = a),
                        ),
                    ],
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
                  const SizedBox(height: 12),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text(
                      '合并子会话统计',
                      style: TextStyle(fontSize: 14),
                    ),
                    value: rollup,
                    onChanged: (v) => setModalState(() => rollup = v),
                  ),
                  const SizedBox(height: 14),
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
    final c = context.qingya;
    final width = MediaQuery.sizeOf(context).width;
    final wide = isWideLayout(context);
    // 安全断点：仅在足够宽裕时展示 8 列桌面数据表，中等宽度自动切精致卡片
    final useTable = width >= 1150;

    final status = ref.watch(statusRepositoryProvider);
    final hist = ref.watch(sessionHistoryRepositoryProvider);
    final usageAgents = ref.watch(usageRepositoryProvider).availableAgents;
    final machines = status.machines;
    final hq = hist.query;

    if (hq.query != _searchCtrl.text && !(_searchDebounce?.isActive ?? false)) {
      _searchCtrl.value = TextEditingValue(
        text: hq.query,
        selection: TextSelection.collapsed(offset: hq.query.length),
      );
    }

    final agentOptions = buildUsageAgentOptions(
      [
        ...usageAgents,
        for (final h in hist.items) h.agent,
      ],
      hq.agent.isEmpty ? null : hq.agent,
    );

    final validMachine = machines.any((m) => m.machineId == hq.machineId)
        ? hq.machineId
        : '';

    final activeFilterCount = [
      hq.agent.isNotEmpty,
      validMachine.isNotEmpty,
      hq.range != SessionHistoryRange.all || hq.hasCustomDate,
      !hq.rollupSubagents,
      hq.sort != 'last_at',
    ].where((e) => e).length;

    void updateSort(String nextSort) {
      unawaited(
        ref
            .read(sessionHistoryRepositoryProvider.notifier)
            .setQuery(hq.copyWith(sort: nextSort)),
      );
    }

    final listContent = ListView(
      controller: _scrollCtrl,
      physics: const AlwaysScrollableScrollPhysics(
        parent: BouncingScrollPhysics(),
      ),
      padding: EdgeInsets.fromLTRB(
        wide ? 24 : 16,
        16,
        wide ? 24 : 16,
        36,
      ),
      children: [
        // 柔和搜索 + 筛选行（去掉厚重卡片外框）
        Row(
          children: [
            Expanded(
              child: SizedBox(
                height: 42,
                child: TextField(
                  controller: _searchCtrl,
                  onChanged: _onSearchChanged,
                  style: TextStyle(fontSize: 13.5, color: c.textPrimary),
                  decoration: InputDecoration(
                    hintText: '搜索会话、项目或模型',
                    prefixIcon: Icon(
                      Icons.search_rounded,
                      size: 18,
                      color: c.textTertiary,
                    ),
                    suffixIcon: _searchCtrl.text.isEmpty
                        ? null
                        : IconButton(
                            onPressed: () {
                              _searchCtrl.clear();
                              unawaited(
                                ref
                                    .read(
                                      sessionHistoryRepositoryProvider.notifier,
                                    )
                                    .setQuery(hq.copyWith(query: '')),
                              );
                              setState(() {});
                            },
                            icon: Icon(
                              Icons.close_rounded,
                              size: 16,
                              color: c.textTertiary,
                            ),
                          ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 10),
            QingyaHeaderActionPill(
              label: activeFilterCount > 0 ? '筛选 ($activeFilterCount)' : '筛选',
              icon: Icons.filter_list_rounded,
              primary: activeFilterCount > 0,
              onTap: () => _showFilterSheet(
                hq: hq,
                agentOptions: agentOptions,
                machines: machines,
              ),
            ),
          ],
        ),
        if (wide || hq.hasCustomDate || activeFilterCount > 0) ...[
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (hq.hasCustomDate)
                InputChip(
                  label: Text(hq.customDateLabel ?? '自定义日期'),
                  onDeleted: () => unawaited(
                    ref
                        .read(sessionHistoryRepositoryProvider.notifier)
                        .setQuery(hq.copyWith(clearCustomDate: true)),
                  ),
                ),
              if (wide)
                for (final r in SessionHistoryRange.values)
                  FilterPill(
                    label: _rangeLabel(r),
                    selected: !hq.hasCustomDate && hq.range == r,
                    onTap: () => unawaited(
                      ref
                          .read(sessionHistoryRepositoryProvider.notifier)
                          .setQuery(
                            hq.copyWith(range: r, clearCustomDate: true),
                          ),
                    ),
                  ),
              if (hq.agent.isNotEmpty)
                InputChip(
                  label: Text(agentDisplayName(hq.agent)),
                  onDeleted: () => unawaited(
                    ref
                        .read(sessionHistoryRepositoryProvider.notifier)
                        .setQuery(hq.copyWith(agent: '')),
                  ),
                ),
              if (validMachine.isNotEmpty)
                InputChip(
                  label: Text(
                    machines
                        .firstWhere((m) => m.machineId == validMachine)
                        .machineName,
                  ),
                  onDeleted: () => unawaited(
                    ref
                        .read(sessionHistoryRepositoryProvider.notifier)
                        .setQuery(hq.copyWith(machineId: '')),
                  ),
                ),
              if (activeFilterCount > 0 || hq.query.isNotEmpty)
                TextButton(
                  onPressed: () {
                    _searchCtrl.clear();
                    unawaited(
                      ref
                          .read(sessionHistoryRepositoryProvider.notifier)
                          .setQuery(const SessionHistoryQueryState()),
                    );
                  },
                  child: const Text('清空'),
                ),
            ],
          ),
        ],
        if (!wide && hist.total > 0 && hist.items.isNotEmpty) ...[
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Text(
              '共 ${hist.total} 条历史会话',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                fontFeatures: kTabularFigures,
                color: c.textTertiary,
              ),
            ),
          ),
          const SizedBox(height: 10),
        ] else
          const SizedBox(height: 16),
        if (hist.loading && hist.items.isEmpty)
          const QingyaListSkeleton(itemCount: 5)
        else if (hist.error != null && hist.items.isEmpty)
          DashboardCard(
            child: EmptyState(
              icon: Icons.error_outline_rounded,
              title: '加载失败',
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
                  : '暂无历史会话',
            ),
          )
        else if (useTable)
          Container(
            decoration: BoxDecoration(
              color: c.card,
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(color: c.hairline),
              boxShadow: c.cardShadow,
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(
                  height: 40,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  decoration: BoxDecoration(
                    color: c.surfaceSubtle.withValues(alpha: 0.55),
                    border: Border(bottom: BorderSide(color: c.divider)),
                  ),
                  child: Row(
                    children: [
                      const SizedBox(
                        width: 112,
                        child: _TableHeadCell(label: '渠道'),
                      ),
                      const Expanded(
                        flex: 5,
                        child: _TableHeadCell(label: '会话与项目'),
                      ),
                      const SizedBox(width: 10),
                      const SizedBox(
                        width: 110,
                        child: _TableHeadCell(label: '设备'),
                      ),
                      const SizedBox(width: 10),
                      const SizedBox(
                        width: 136,
                        child: _TableHeadCell(label: '模型'),
                      ),
                      const SizedBox(width: 10),
                      SizedBox(
                        width: 68,
                        child: _TableHeadCell(
                          label: '耗时',
                          alignEnd: true,
                          sorted: hq.sort == 'duration',
                          onTap: () => updateSort('duration'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      SizedBox(
                        width: 80,
                        child: _TableHeadCell(
                          label: '速度',
                          alignEnd: true,
                          sorted: hq.sort == 'tps',
                          onTap: () => updateSort('tps'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      SizedBox(
                        width: 82,
                        child: _TableHeadCell(
                          label: '用量',
                          alignEnd: true,
                          sorted: hq.sort == 'real_usage',
                          onTap: () => updateSort('real_usage'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      SizedBox(
                        width: 72,
                        child: _TableHeadCell(
                          label: '费用',
                          alignEnd: true,
                          sorted: hq.sort == 'cost',
                          onTap: () => updateSort('cost'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      SizedBox(
                        width: 80,
                        child: _TableHeadCell(
                          label: '时间',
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
                    onTap: () => _openSession(hist.items[i]),
                  ),
                ],
              ],
            ),
          )
        else
          Column(
            children: [
              for (var i = 0; i < hist.items.length; i++) ...[
                if (i > 0) const SizedBox(height: 10),
                _HistorySessionCard(
                  item: hist.items[i],
                  onTap: () => _openSession(hist.items[i]),
                ),
              ],
            ],
          ),
        if (hist.items.isNotEmpty) ...[
          const SizedBox(height: 18),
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
                        child: Text('加载更多 (${hist.items.length}/${hist.total})'),
                      )
                    : Text(
                        '共 ${hist.total} 条历史会话',
                        style: TextStyle(fontSize: 12, color: c.textTertiary),
                      ),
          ),
        ],
      ],
    );

    final scrollBody = wide
        ? Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1360),
              child: listContent,
            ),
          )
        : QingyaRefreshIndicator(
            onRefresh: () =>
                ref.read(sessionHistoryRepositoryProvider.notifier).refresh(),
            child: listContent,
          );

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: '历史会话',
            leading: QingyaHeaderIconButton(
              icon: Icons.arrow_back_ios_new_rounded,
              tooltip: '返回实时会话',
              onTap: () {
                if (context.canPop()) {
                  context.pop();
                } else {
                  context.go('/sessions');
                }
              },
            ),
            titleTrailing: wide && hist.total > 0
                ? Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2.5,
                    ),
                    decoration: BoxDecoration(
                      color: c.surfaceSubtle,
                      borderRadius: BorderRadius.circular(QingyaRadius.pill),
                    ),
                    child: Text(
                      '${hist.total}',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        fontFeatures: kTabularFigures,
                        color: c.textSecondary,
                      ),
                    ),
                  )
                : null,
            actions: [
              if (wide)
                QingyaHeaderIconButton(
                  icon: Icons.refresh_rounded,
                  tooltip: '刷新',
                  loading: hist.loading,
                  onTap: () => unawaited(
                    ref
                        .read(sessionHistoryRepositoryProvider.notifier)
                        .refresh(),
                  ),
                ),
            ],
          ),
          Expanded(child: scrollBody),
        ],
      ),
    );
  }
}

class _TableHeadCell extends StatelessWidget {
  const _TableHeadCell({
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
            fontSize: 11.5,
            fontWeight: sorted ? FontWeight.w600 : FontWeight.w500,
            color: sorted ? c.textPrimary : c.textTertiary,
          ),
        ),
        if (sorted) ...[
          const SizedBox(width: 3),
          Icon(Icons.arrow_downward_rounded, size: 12, color: c.textPrimary),
        ],
      ],
    );
    if (onTap == null) return content;
    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.xs),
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
    final title =
        item.title.trim().isNotEmpty ? item.title.trim() : item.sessionId;
    final project = _shortDirName(item.cwd);
    final modelText = item.models.isEmpty
        ? '—'
        : (item.models.length == 1
            ? item.models.first
            : '${item.models.first} +${item.models.length - 1}');

    return Material(
      color: Colors.transparent,
      child: InkWell(
        hoverColor: c.surfaceSubtle.withValues(alpha: 0.55),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              SizedBox(
                width: 112,
                child: AgentBadge(agent: item.agent, compact: true),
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
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: c.textPrimary,
                            ),
                          ),
                        ),
                        if (item.subagentCount > 0) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1.5,
                            ),
                            decoration: BoxDecoration(
                              color: c.primarySoft,
                              borderRadius:
                                  BorderRadius.circular(QingyaRadius.pill),
                            ),
                            child: Text(
                              '+${item.subagentCount}',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                                color: c.primary,
                                fontFeatures: kTabularFigures,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    if (project.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        project,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: c.textTertiary,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 110,
                child: Text(
                  item.machineName.isNotEmpty
                      ? item.machineName
                      : item.machineId,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12.5, color: c.textSecondary),
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 136,
                child: item.models.isEmpty
                    ? Text(
                        modelText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: qingyaMonoStyle(
                          size: 11.5,
                          color: c.textSecondary,
                          tabular: false,
                        ),
                      )
                    : Row(
                        children: [
                          ModelIcon(model: item.models.first, size: 14),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              modelText,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: qingyaMonoStyle(
                                size: 11.5,
                                color: c.textSecondary,
                                tabular: false,
                              ),
                            ),
                          ),
                        ],
                      ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 68,
                child: Text(
                  formatDurationSeconds(item.durationSec),
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: c.textSecondary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 80,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      formatTps(item.metrics.avgTps),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: item.metrics.avgTps != null &&
                                item.metrics.avgTps! > 0
                            ? FontWeight.w600
                            : FontWeight.w400,
                        color: item.metrics.avgTps != null &&
                                item.metrics.avgTps! > 0
                            ? c.textPrimary
                            : c.textTertiary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                    if (item.metrics.avgTtftMs != null &&
                        item.metrics.avgTtftMs! > 0) ...[
                      const SizedBox(height: 1.5),
                      Text(
                        '首字 ${formatTtftMs(item.metrics.avgTtftMs)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10.5,
                          color: c.textTertiary,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 82,
                child: Text(
                  formatTokens(item.metrics.realUsage, empty: '0'),
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 72,
                child: Text(
                  formatUsd(
                    item.metrics.estimatedCostUsd,
                    priced: item.metrics.priced,
                  ),
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: c.textSecondary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 80,
                child: Text(
                  formatRelativeTime(item.lastAt, empty: '—'),
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 12,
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

class _HistorySessionCard extends StatelessWidget {
  const _HistorySessionCard({
    required this.item,
    required this.onTap,
  });

  final SessionHistoryItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final title =
        item.title.trim().isNotEmpty ? item.title.trim() : item.sessionId;
    final project = _shortDirName(item.cwd);
    final machineLabel =
        item.machineName.isNotEmpty ? item.machineName : item.machineId;
    final metaLine = [
      if (project.isNotEmpty) project,
      if (machineLabel.isNotEmpty) machineLabel,
    ].join(' · ');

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
            hoverColor: c.surfaceSubtle.withValues(alpha: 0.45),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.all(15),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: AgentBadge(agent: item.agent, compact: true),
                      ),
                      Text(
                        formatRelativeTime(item.lastAt, empty: '—'),
                        style: TextStyle(
                          fontSize: 11.5,
                          color: c.textTertiary,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: c.textPrimary,
                      height: 1.35,
                    ),
                  ),
                  if (metaLine.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(
                      metaLine,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: c.textSecondary,
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: Wrap(
                          spacing: 10,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              formatTokens(item.metrics.realUsage, empty: '0'),
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: c.textPrimary,
                                fontFeatures: kTabularFigures,
                              ),
                            ),
                            Text(
                              formatUsd(
                                item.metrics.estimatedCostUsd,
                                priced: item.metrics.priced,
                              ),
                              style: TextStyle(
                                fontSize: 12,
                                color: c.textSecondary,
                                fontFeatures: kTabularFigures,
                              ),
                            ),
                            if (item.durationSec > 0)
                              Text(
                                formatDurationSeconds(item.durationSec),
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: c.textTertiary,
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                            if (item.metrics.avgTps != null &&
                                item.metrics.avgTps! > 0)
                              Text(
                                formatTps(item.metrics.avgTps),
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w500,
                                  color: c.agentCodex,
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                            if (item.metrics.avgTtftMs != null &&
                                item.metrics.avgTtftMs! > 0)
                              Text(
                                '首字 ${formatTtftMs(item.metrics.avgTtftMs)}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: c.working,
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                            if (item.metrics.cacheSavedUsd != null &&
                                item.metrics.cacheSavedUsd! > 0)
                              Text(
                                '省 ${formatCacheSavedUsd(item.metrics.cacheSavedUsd)}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: c.done,
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                            if (item.subagentCount > 0)
                              Text(
                                '+${item.subagentCount} 子会话',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w500,
                                  color: c.primary,
                                ),
                              ),
                          ],
                        ),
                      ),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 17,
                        color: c.textTertiary,
                      ),
                    ],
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
