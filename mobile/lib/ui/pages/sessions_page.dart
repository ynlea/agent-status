import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/desktop/desktop_platform.dart';
import '../../data/desktop/window_controller.dart';
import '../../data/prefs/active_connection.dart';
import '../../data/prefs/settings_store.dart';
import '../../data/repo/quota_repository.dart';
import '../../data/repo/session_history_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../data/repo/usage_repository.dart';
import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/liquid_nav_bar.dart';
import '../widgets/common/model_icon.dart';
import '../widgets/common/skeleton.dart';
import '../widgets/common/smooth_scroll.dart';
import '../widgets/empty_state.dart';
import '../widgets/session_card.dart';
import '../widgets/session_live_flow_panel.dart';
import 'session_detail_page.dart';

enum _SessionStatusFilter { all, confirm, working, done }

enum _SessionSort { updated, usage, duration }

enum _SessionViewMode { flow, grid }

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

class _SessionsPageState extends ConsumerState<SessionsPage>
    with WidgetsBindingObserver {
  static const Duration _liveWorkingPollInterval = Duration(seconds: 5);
  static const Duration _liveCalmPollInterval = Duration(seconds: 20);
  static const Duration _todayFallbackMinInterval = Duration(seconds: 15);

  final _scrollCtrl = QingyaScrollController();
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();
  bool _searchExpanded = false;
  String _query = '';
  _SessionStatusFilter _statusFilter = _SessionStatusFilter.all;
  String _agentFilter = '';
  String _machineFilter = '';
  bool _includeIdle = false;
  _SessionSort _sort = _SessionSort.updated;
  _SessionViewMode _viewMode = _SessionViewMode.flow;
  SessionFlowTargetMode _flowTargetMode = SessionFlowTargetMode.model;

  ProviderSubscription<UsageUpdateSignal>? _usageSignalSub;
  ProviderSubscription<int>? _historyTriggerSub;
  ProviderSubscription<ActiveConnection>? _connSub;
  Timer? _livePollTimer;
  Duration? _livePollPeriod;
  int _livePollTick = 0;
  DateTime? _lastTodaySilentAt;
  bool _branchVisible = false;
  bool _appForeground = true;
  bool _desktopBackgrounded = false;
  bool _hasLiveSessions = false;
  StreamSubscription<DesktopWindowMode>? _desktopModeSub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (isQingyaDesktop) {
      _desktopBackgrounded = QingyaWindowController.instance.isBackground;
      _desktopModeSub = QingyaWindowController.instance.modeStream.listen(
        (mode) {
          final nextBg = mode != DesktopWindowMode.normal;
          if (_desktopBackgrounded == nextBg) return;
          _desktopBackgrounded = nextBg;
          _syncLiveTelemetryTimer(
            forceImmediate: !nextBg && _branchVisible && _appForeground,
          );
        },
      );
    }
    _searchFocus.addListener(_handleSearchFocusChanged);
    _usageSignalSub = ref.listenManual<UsageUpdateSignal>(
      usageUpdateSignalProvider,
      (prev, next) {
        if (next.seq != prev?.seq && next.seq > 0) {
          _onRealtimeUsageSignal();
        }
      },
    );
    _historyTriggerSub = ref.listenManual<int>(
      statusRepositoryProvider.select((s) => s.historyTriggerSeq),
      (prev, next) {
        if (next != prev && next > 0) {
          _onRealtimeUsageSignal();
        }
      },
    );
    _connSub = ref.listenManual<ActiveConnection>(
      activeConnectionProvider,
      (prev, next) {
        if (prev?.endpointKey != next.endpointKey) {
          _syncLiveTelemetryTimer(forceImmediate: next.canRequestApi);
        }
      },
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(
        ref.read(sessionHistoryRepositoryProvider.notifier).ensureLoaded(),
      );
      _syncLiveTelemetryTimer();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = ShellBranchScope.isVisibleOf(context);
    if (_branchVisible != visible) {
      final becameVisible = visible && !_branchVisible;
      _branchVisible = visible;
      _syncLiveTelemetryTimer(forceImmediate: becameVisible);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final nextFg = state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
    if (_appForeground == nextFg) return;
    _appForeground = nextFg;
    _syncLiveTelemetryTimer(forceImmediate: nextFg && _branchVisible);
  }

  bool get _canRunLiveTelemetry {
    if (!mounted || !_branchVisible || !_appForeground || _desktopBackgrounded) {
      return false;
    }
    return ref.read(activeConnectionProvider).canRequestApi;
  }

  void _onRealtimeUsageSignal() {
    if (!_canRunLiveTelemetry) return;
    ref
        .read(sessionHistoryRepositoryProvider.notifier)
        .scheduleLiveMetricsRefresh();
    _maybeRefreshTodayFallback();
  }

  void _maybeRefreshTodayFallback({bool force = false}) {
    if (!_canRunLiveTelemetry) return;
    final now = DateTime.now();
    if (!force &&
        _lastTodaySilentAt != null &&
        now.difference(_lastTodaySilentAt!) < _todayFallbackMinInterval) {
      return;
    }
    _lastTodaySilentAt = now;
    unawaited(
      ref.read(todayOverviewUsageProvider.notifier).refresh(silent: true),
    );
  }

  void _syncLiveTelemetryTimer({bool forceImmediate = false}) {
    if (!_canRunLiveTelemetry) {
      _livePollTimer?.cancel();
      _livePollTimer = null;
      _livePollPeriod = null;
      return;
    }
    final desired = _hasLiveSessions
        ? _liveWorkingPollInterval
        : _liveCalmPollInterval;
    if (_livePollTimer == null || _livePollPeriod != desired) {
      _livePollTimer?.cancel();
      _livePollPeriod = desired;
      _livePollTick = 0;
      _livePollTimer = Timer.periodic(desired, (_) => _onLivePollTick());
    }
    if (forceImmediate) {
      unawaited(
        ref.read(sessionHistoryRepositoryProvider.notifier).refreshLiveMetrics(),
      );
      _maybeRefreshTodayFallback();
    }
  }

  void _onLivePollTick() {
    if (!_canRunLiveTelemetry) {
      _livePollTimer?.cancel();
      _livePollTimer = null;
      _livePollPeriod = null;
      return;
    }
    _livePollTick++;
    unawaited(
      ref.read(sessionHistoryRepositoryProvider.notifier).refreshLiveMetrics(),
    );
    // 每 3 个工作轮询周期（约 15 秒）或静息周期同步一次状态快照与今日兜底指标。
    if (!_hasLiveSessions || _livePollTick % 3 == 0) {
      unawaited(ref.read(statusRepositoryProvider.notifier).softRefresh());
      _maybeRefreshTodayFallback();
    }
  }

  Future<void> _refreshAllLive() async {
    await Future.wait([
      ref.read(statusRepositoryProvider.notifier).refresh(),
      ref
          .read(sessionHistoryRepositoryProvider.notifier)
          .refreshLiveMetrics(force: true),
      ref.read(todayOverviewUsageProvider.notifier).refresh(silent: true),
      ref.read(quotaRepositoryProvider.notifier).refresh(silent: true),
    ]);
  }

  void _handleSearchFocusChanged() {
    if (!_searchFocus.hasFocus &&
        _searchExpanded &&
        _searchCtrl.text.trim().isEmpty) {
      setState(() => _searchExpanded = false);
    }
  }

  void _openSearch() {
    setState(() => _searchExpanded = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _searchExpanded) {
        _searchFocus.requestFocus();
      }
    });
  }

  void _closeOrClearSearch() {
    if (_searchCtrl.text.isNotEmpty) {
      _searchCtrl.clear();
      setState(() => _query = '');
      _searchFocus.requestFocus();
    } else {
      _searchFocus.unfocus();
      setState(() => _searchExpanded = false);
    }
  }

  @override
  void dispose() {
    unawaited(_desktopModeSub?.cancel() ?? Future.value());
    _livePollTimer?.cancel();
    _livePollTimer = null;
    _usageSignalSub?.close();
    _historyTriggerSub?.close();
    _connSub?.close();
    WidgetsBinding.instance.removeObserver(this);
    _scrollCtrl.dispose();
    _searchFocus.removeListener(_handleSearchFocusChanged);
    _searchFocus.dispose();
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
    return ShellFreezeConsumer(builder: _buildContent);
  }

  Widget _buildContent(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final wide = isWideLayout(context);

    final status = ref.watch(statusRepositoryProvider);
    final hist = ref.watch(sessionHistoryRepositoryProvider);
    final todayMetrics =
        ref.watch(todayOverviewUsageProvider).valueOrNull?.summary.metrics;
    final quotaState = ref.watch(quotaRepositoryProvider);
    final sproutEnabled = ref.watch(
      settingsProvider.select((s) => s.islandSproutEnabled),
    );
    final machines = status.machines;
    final machineMap = {for (final m in machines) m.machineId: m.machineName};
    final liveHistoryItems = hist.effectiveLiveItems;
    final liveHistoryByKey = <String, SessionHistoryItem>{};
    for (final item in liveHistoryItems) {
      final k = '${item.machineId}|${item.agent}|${item.sessionId}';
      liveHistoryByKey.putIfAbsent(k, () => item);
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
      final key = '${s.machineId}|${s.agent}|${s.sessionId}';
      final liveTokens = liveHistoryByKey[key]?.metrics.realUsage ?? 0;
      final mergedUsage =
          liveTokens > (s.realUsage ?? 0) ? liveTokens : s.realUsage;
      return (name == null && mergedUsage == s.realUsage)
          ? s
          : s.copyWith(
              machineName: name ?? s.machineName,
              realUsage: mergedUsage,
            );
    }).toList();

    final confirmTotal =
        roots.where((s) => s.state == SessionState.confirm).length;
    final workingTotal =
        roots.where((s) => s.state == SessionState.working).length;
    final doneTotal = roots.where((s) => s.state == SessionState.done).length;
    final nextHasLiveSessions = workingTotal > 0 || confirmTotal > 0;
    if (_hasLiveSessions != nextHasLiveSessions) {
      _hasLiveSessions = nextHasLiveSessions;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncLiveTelemetryTimer();
      });
    }
    final activeTotal = confirmTotal + workingTotal + doneTotal;
    final activeUsageTotal = roots
        .where((s) => s.state.isActive)
        .fold<int>(0, (acc, s) => acc + (s.realUsage ?? 0));
    final activeMachineCount = roots
        .where((s) => s.state.isActive && s.machineId.isNotEmpty)
        .map((s) => s.machineId)
        .toSet()
        .length;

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
    final showControls = activeTotal > 0 || hasAnyFilter;
    final screenWidth = MediaQuery.sizeOf(context).width;
    final inlineStatusInHeader = wide && screenWidth >= 1180;
    final desktopSearchWidth = screenWidth >= 1680
        ? 280.0
        : ((inlineStatusInHeader && screenWidth < 1300) ? 168.0 : 210.0);

    final statusSegment = _SessionStatusSegment(
      value: _statusFilter,
      allCount: activeTotal,
      confirmCount: confirmTotal,
      workingCount: workingTotal,
      doneCount: doneTotal,
      compact: !wide,
      onChanged: (next) => setState(() => _statusFilter = next),
    );

    final sortMenu = _SessionSortMenu(
      value: _sort,
      compact: !wide,
      onSelected: (next) => setState(() => _sort = next),
    );

    final hPad = qingyaHorizontalPadding(context);
    final listPadding = EdgeInsets.fromLTRB(
      hPad,
      wide ? 16 : 12,
      hPad,
      wide ? 32 : kFloatingDockClearance,
    );

    final listContent = LayoutBuilder(
      builder: (context, constraints) {
        final contentWidth = (constraints.maxWidth - listPadding.horizontal)
            .clamp(0.0, kQingyaFluidMaxWidth);
        final canRenderFlow = wide && contentWidth >= 740;
        final useFlowView = canRenderFlow && _viewMode == _SessionViewMode.flow;
        // 扣减顶部脉搏栏与上下留白后，将剩余可视高度透传给流向舞台，让其在大屏上自然满屏居中。
        final topReserve = listPadding.top +
            (wide && showControls ? 44.0 : 0.0) +
            listPadding.bottom;
        final flowAvailableHeight = constraints.hasBoundedHeight
            ? (constraints.maxHeight - topReserve).clamp(320.0, 1400.0)
            : null;
        final cols = qingyaGridColumns(
          contentWidth,
          minCardWidth: 330,
          maxColumns: 5,
          gap: 12,
        );
        final rowCount = cols == 1
            ? filtered.length
            : (filtered.length + cols - 1) ~/ cols;
        final flowVm = useFlowView
            ? buildSessionFlowViewModel(
                sessions: filtered,
                machines: machines,
                childCountByParent: childCountByParent,
                historyItems: liveHistoryItems,
                targetMode: _flowTargetMode,
                todayMetrics: todayMetrics,
                quotas: quotaState.quotas,
                connected: status.connected,
              )
            : null;

        final isInitialLoading = status.loading &&
            status.sessions.isEmpty &&
            status.machines.isEmpty;

        // 桌面宽屏活跃流向态采用「一屏锁定舞台」：中枢永远居中不动，左右两栏各自独立轻滚。
        if (!isInitialLoading &&
            filtered.isNotEmpty &&
            useFlowView &&
            flowVm != null &&
            constraints.hasBoundedHeight) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(
                  listPadding.left,
                  listPadding.top,
                  listPadding.right,
                  0,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    QingyaDisconnectBanner(
                      connected: status.connected,
                      error: status.error,
                      connection: ref.watch(activeConnectionProvider),
                      onRetry: () => unawaited(
                        ref.read(statusRepositoryProvider.notifier).refresh(),
                      ),
                    ),
                    if (wide && showControls) ...[
                      _SessionsPulseBar(
                        activeTotal: activeTotal,
                        confirmTotal: confirmTotal,
                        workingTotal: workingTotal,
                        doneTotal: doneTotal,
                        visibleCount: filtered.length,
                        activeUsageTotal: activeUsageTotal,
                        activeMachineCount: activeMachineCount,
                        hasAnyFilter: hasAnyFilter,
                        canRenderFlow: canRenderFlow,
                        viewMode: _viewMode,
                        targetMode: _flowTargetMode,
                        onViewModeChanged: (next) =>
                            setState(() => _viewMode = next),
                        onTargetModeChanged: (next) =>
                            setState(() => _flowTargetMode = next),
                        onResetFilters: () {
                          _searchCtrl.clear();
                          _searchFocus.unfocus();
                          setState(() {
                            _query = '';
                            _searchExpanded = false;
                            _statusFilter = _SessionStatusFilter.all;
                            _agentFilter = '';
                            _machineFilter = '';
                            _includeIdle = false;
                            _sort = _SessionSort.updated;
                          });
                        },
                      ),
                      const SizedBox(height: 10),
                    ],
                  ],
                ),
              ),
              Expanded(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    listPadding.left,
                    0,
                    listPadding.right,
                    12,
                  ),
                  child: SessionLiveFlowPanel(
                    viewModel: flowVm,
                    targetMode: _flowTargetMode,
                    availableHeight: flowAvailableHeight,
                    sproutEnabled: sproutEnabled,
                    onSelectSession: _openSession,
                  ),
                ),
              ),
            ],
          );
        }

        return CustomScrollView(
          controller: _scrollCtrl,
          physics: qingyaScrollPhysics(alwaysScrollable: true),
          cacheExtent: kQingyaScrollCacheExtent,
          slivers: [
            SliverPadding(
              padding: EdgeInsets.fromLTRB(
                listPadding.left,
                listPadding.top,
                listPadding.right,
                0,
              ),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    QingyaDisconnectBanner(
                      connected: status.connected,
                      error: status.error,
                      connection: ref.watch(activeConnectionProvider),
                      onRetry: () => unawaited(
                        ref.read(statusRepositoryProvider.notifier).refresh(),
                      ),
                    ),
                    // 宽屏无框轻芽实时脉搏栏（对齐代理页风格，紧凑呈现实时分布、去向维度与流向/列表切换）
                    if (wide && showControls) ...[
                      _SessionsPulseBar(
                        activeTotal: activeTotal,
                        confirmTotal: confirmTotal,
                        workingTotal: workingTotal,
                        doneTotal: doneTotal,
                        visibleCount: filtered.length,
                        activeUsageTotal: activeUsageTotal,
                        activeMachineCount: activeMachineCount,
                        hasAnyFilter: hasAnyFilter,
                        canRenderFlow: canRenderFlow,
                        viewMode: _viewMode,
                        targetMode: _flowTargetMode,
                        onViewModeChanged: (next) =>
                            setState(() => _viewMode = next),
                        onTargetModeChanged: (next) =>
                            setState(() => _flowTargetMode = next),
                        onResetFilters: () {
                          _searchCtrl.clear();
                          _searchFocus.unfocus();
                          setState(() {
                            _query = '';
                            _searchExpanded = false;
                            _statusFilter = _SessionStatusFilter.all;
                            _agentFilter = '';
                            _machineFilter = '';
                            _includeIdle = false;
                            _sort = _SessionSort.updated;
                          });
                        },
                      ),
                      const SizedBox(height: 12),
                    ],
                    // 手机端单行紧凑工具条（保持顶栏纯图标统一契约，点击搜索向左平滑展开输入框）
                    if (!wide && showControls) ...[
                      LayoutBuilder(
                        builder: (context, barConstraints) {
                          final expandedW = (barConstraints.maxWidth - 8)
                              .clamp(160.0, 520.0);
                          return SizedBox(
                            height: 36,
                            child: Row(
                              children: [
                                if (!_searchExpanded) ...[
                                  Expanded(
                                    child: SingleChildScrollView(
                                      scrollDirection: Axis.horizontal,
                                      child: statusSegment,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                ] else
                                  const Spacer(),
                                _ExpandableSearchBox(
                                  controller: _searchCtrl,
                                  focusNode: _searchFocus,
                                  expanded: _searchExpanded,
                                  expandedWidth: expandedW,
                                  hasQuery: _query.trim().isNotEmpty,
                                  onOpen: _openSearch,
                                  onCloseOrClear: _closeOrClearSearch,
                                  onChanged: (v) => setState(() => _query = v),
                                ),
                                if (!_searchExpanded) ...[
                                  const SizedBox(width: 6),
                                  sortMenu,
                                  const SizedBox(width: 6),
                                  _CompactToolbarIconBtn(
                                    icon: Icons.filter_list_rounded,
                                    tooltip: '更多筛选',
                                    active: extraFilterCount > 0,
                                    onTap: () => _showLiveFilterSheet(
                                      agentOptions: agentOptions,
                                      machines: machines,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          );
                        },
                      ),
                      const SizedBox(height: 12),
                    ],
                  ],
                ),
              ),
            ),
            if (status.loading &&
                status.sessions.isEmpty &&
                status.machines.isEmpty)
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                  listPadding.left,
                  0,
                  listPadding.right,
                  listPadding.bottom,
                ),
                sliver: SliverToBoxAdapter(
                  child: QingyaSessionsSkeleton(columns: cols),
                ),
              )
            else if (filtered.isEmpty)
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                  listPadding.left,
                  0,
                  listPadding.right,
                  listPadding.bottom,
                ),
                sliver: SliverToBoxAdapter(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (!hasAnyFilter && useFlowView && flowVm != null) ...[
                        SessionLiveFlowPanel(
                          viewModel: flowVm,
                          targetMode: _flowTargetMode,
                          availableHeight: flowAvailableHeight,
                          sproutEnabled: sproutEnabled,
                          onSelectSession: _openSession,
                        ),
                        const SizedBox(height: 6),
                        Center(
                          child: OutlinedButton.icon(
                            onPressed: _openHistoryPage,
                            icon: const Icon(
                              Icons.history_rounded,
                              size: 16,
                            ),
                            label: const Text('查看历史会话'),
                          ),
                        ),
                      ] else
                        DashboardCard(
                          child: EmptyState(
                            icon: hasAnyFilter
                                ? Icons.search_off_rounded
                                : Icons.bolt_outlined,
                            title:
                                hasAnyFilter ? '没有匹配的实时会话' : '当前没有活跃会话',
                            subtitle: hasAnyFilter
                                ? '调整筛选条件后重新查看'
                                : '新的运行中任务会第一时间出现在这里',
                            action: hasAnyFilter
                                ? TextButton(
                                    onPressed: () {
                                      _searchCtrl.clear();
                                      _searchFocus.unfocus();
                                      setState(() {
                                        _query = '';
                                        _searchExpanded = false;
                                        _statusFilter =
                                            _SessionStatusFilter.all;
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
                                    icon: const Icon(
                                      Icons.history_rounded,
                                      size: 16,
                                    ),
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
                        if (cols >= 2 && recentHistory.length > 1)
                          IntrinsicHeight(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (var i = 0; i < recentHistory.length; i++) ...[
                                  if (i > 0) const SizedBox(width: 12),
                                  Expanded(
                                    child: _HistorySessionCard(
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
                                  ),
                                ],
                              ],
                            ),
                          )
                        else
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
                    ],
                  ),
                ),
              )
            else if (useFlowView && flowVm != null)
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                  listPadding.left,
                  0,
                  listPadding.right,
                  wide ? 16 : listPadding.bottom,
                ),
                sliver: SliverToBoxAdapter(
                  child: SessionLiveFlowPanel(
                    viewModel: flowVm,
                    targetMode: _flowTargetMode,
                    availableHeight: flowAvailableHeight,
                    sproutEnabled: sproutEnabled,
                    onSelectSession: _openSession,
                  ),
                ),
              )
            else
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                  listPadding.left,
                  0,
                  listPadding.right,
                  listPadding.bottom,
                ),
                sliver: SliverList.builder(
                  itemCount: rowCount,
                  itemBuilder: (context, rowIdx) {
                    final filterSig =
                        '${_statusFilter.name}|$_agentFilter|$_machineFilter|$_includeIdle|${_sort.name}|${_query.trim().isNotEmpty}';
                    if (cols == 1) {
                      final s = filtered[rowIdx];
                      final cardKey =
                          '${s.machineId}|${s.agent}|${s.sessionId}';
                      return Padding(
                        padding: EdgeInsets.only(top: rowIdx == 0 ? 0 : 10),
                        child: QingyaEntrance(
                          key: ValueKey('session-in-$filterSig-$cardKey'),
                          index: rowIdx,
                          child: SessionCard(
                            key: ValueKey(cardKey),
                            session: s,
                            compact: !wide,
                            subagentCount: childCountByParent[cardKey] ?? 0,
                            onTap: () => _openSession(s),
                          ),
                        ),
                      );
                    }
                    final start = rowIdx * cols;
                    return Padding(
                      padding: EdgeInsets.only(top: rowIdx == 0 ? 0 : 12),
                      child: IntrinsicHeight(
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (var col = 0; col < cols; col++) ...[
                              if (col > 0) const SizedBox(width: 12),
                              Expanded(
                                child: start + col < filtered.length
                                    ? () {
                                        final item = filtered[start + col];
                                        final cardKey =
                                            '${item.machineId}|${item.agent}|${item.sessionId}';
                                        return QingyaEntrance(
                                          key: ValueKey(
                                            'session-in-$filterSig-$cardKey',
                                          ),
                                          index: start + col,
                                          child: SessionCard(
                                            key: ValueKey(cardKey),
                                            session: item,
                                            subagentCount:
                                                childCountByParent[cardKey] ??
                                                    0,
                                            onTap: () => _openSession(item),
                                          ),
                                        );
                                      }()
                                    : const SizedBox.shrink(),
                              ),
                            ],
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        );
      },
    );

    final scrollBody = wide
        ? Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: kQingyaFluidMaxWidth),
              child: listContent,
            ),
          )
        : QingyaRefreshIndicator(
            onRefresh: _refreshAllLive,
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
              if (inlineStatusInHeader && showControls) statusSegment,
              if (wide && showControls) ...[
                _ExpandableSearchBox(
                  controller: _searchCtrl,
                  focusNode: _searchFocus,
                  expanded: _searchExpanded,
                  expandedWidth: desktopSearchWidth,
                  hasQuery: _query.trim().isNotEmpty,
                  onOpen: _openSearch,
                  onCloseOrClear: _closeOrClearSearch,
                  onChanged: (v) => setState(() => _query = v),
                ),
                sortMenu,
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
                  onTap: () => unawaited(_refreshAllLive()),
                ),
            ],
            bottom: (wide && !inlineStatusInHeader && showControls)
                ? SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: statusSegment,
                  )
                : null,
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
  final _scrollCtrl = QingyaScrollController();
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
    final ultraWide = isUltraWideLayout(context);
    // 安全断点：仅在足够宽裕时展示桌面数据表，中等宽度自动切精致卡片
    final useTable = width >= 1150;

    ref.watch(statusRepositoryProvider.select((s) => s.machineNamesSignature));
    final hist = ref.watch(sessionHistoryRepositoryProvider);
    final usageAgents = ref.watch(
      usageRepositoryProvider.select((u) => u.availableAgents),
    );
    final machines = ref.read(statusRepositoryProvider).machines;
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

    final historyFilterKey =
        '${hq.range.name}|${hq.customFrom ?? ''}|${hq.customTo ?? ''}|${hq.agent}|$validMachine|${hq.sort}|${hq.rollupSubagents}|${hq.query}';

    final hPad = qingyaHorizontalPadding(context);
    final listContent = CustomScrollView(
      controller: _scrollCtrl,
      physics: qingyaScrollPhysics(alwaysScrollable: true),
      cacheExtent: kQingyaScrollCacheExtent,
      slivers: [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(hPad, 16, hPad, 0),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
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
                                              sessionHistoryRepositoryProvider
                                                  .notifier,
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
                      label: activeFilterCount > 0
                          ? '筛选 ($activeFilterCount)'
                          : '筛选',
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
                                  .read(
                                    sessionHistoryRepositoryProvider.notifier,
                                  )
                                  .setQuery(
                                    hq.copyWith(
                                      range: r,
                                      clearCustomDate: true,
                                    ),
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
                                  .read(
                                    sessionHistoryRepositoryProvider.notifier,
                                  )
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
              ],
            ),
          ),
        ),
        if (hist.loading && hist.items.isEmpty)
          SliverPadding(
            padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 36),
            sliver: const SliverToBoxAdapter(
              child: QingyaListSkeleton(itemCount: 5),
            ),
          )
        else if (hist.error != null && hist.items.isEmpty)
          SliverPadding(
            padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 36),
            sliver: SliverToBoxAdapter(
              child: DashboardCard(
                child: EmptyState(
                  icon: Icons.error_outline_rounded,
                  title: '加载失败',
                  subtitle: hist.error!,
                ),
              ),
            ),
          )
        else if (hist.items.isEmpty)
          SliverPadding(
            padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 36),
            sliver: SliverToBoxAdapter(
              child: DashboardCard(
                child: EmptyState(
                  icon: hq.query.isNotEmpty || activeFilterCount > 0
                      ? Icons.search_off_rounded
                      : Icons.history_rounded,
                  title: hq.query.isNotEmpty || activeFilterCount > 0
                      ? '没有匹配的历史会话'
                      : '暂无历史会话',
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
                        height: 40,
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        decoration: BoxDecoration(
                          color: c.surfaceSubtle.withValues(alpha: 0.55),
                          borderRadius: const BorderRadius.vertical(
                            top: Radius.circular(QingyaRadius.md - 1),
                          ),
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
                            SizedBox(
                              width: ultraWide ? 140 : 110,
                              child: const _TableHeadCell(label: '设备'),
                            ),
                            const SizedBox(width: 10),
                            SizedBox(
                              width: ultraWide ? 210 : 136,
                              child: const _TableHeadCell(label: '模型'),
                            ),
                            if (ultraWide) ...[
                              const SizedBox(width: 10),
                              const SizedBox(
                                width: 62,
                                child: _TableHeadCell(
                                  label: '轮次',
                                  alignEnd: true,
                                ),
                              ),
                              const SizedBox(width: 10),
                              const SizedBox(
                                width: 82,
                                child: _TableHeadCell(
                                  label: '缓存',
                                  alignEnd: true,
                                ),
                              ),
                            ],
                            const SizedBox(width: 10),
                            SizedBox(
                              width: ultraWide ? 82 : 68,
                              child: _TableHeadCell(
                                label: '耗时',
                                alignEnd: true,
                                sorted: hq.sort == 'duration',
                                onTap: () => updateSort('duration'),
                              ),
                            ),
                            const SizedBox(width: 10),
                            SizedBox(
                              width: ultraWide ? 96 : 80,
                              child: _TableHeadCell(
                                label: '速度',
                                alignEnd: true,
                                sorted: hq.sort == 'tps',
                                onTap: () => updateSort('tps'),
                              ),
                            ),
                            const SizedBox(width: 10),
                            SizedBox(
                              width: ultraWide ? 98 : 82,
                              child: _TableHeadCell(
                                label: '用量',
                                alignEnd: true,
                                sorted: hq.sort == 'real_usage',
                                onTap: () => updateSort('real_usage'),
                              ),
                            ),
                            const SizedBox(width: 10),
                            SizedBox(
                              width: ultraWide ? 86 : 72,
                              child: _TableHeadCell(
                                label: '费用',
                                alignEnd: true,
                                sorted: hq.sort == 'cost',
                                onTap: () => updateSort('cost'),
                              ),
                            ),
                            const SizedBox(width: 10),
                            SizedBox(
                              width: ultraWide ? 94 : 80,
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
                    ),
                    SliverList.builder(
                      itemCount: hist.items.length,
                      itemBuilder: (context, i) {
                        final item = hist.items[i];
                        final row = _HistoryTableRow(
                          item: item,
                          ultraWide: ultraWide,
                          onTap: () => _openSession(item),
                        );
                        final rowKey = ValueKey(
                          '${item.machineId}|${item.agent}|${item.sessionId}',
                        );
                        final content = i == 0
                            ? row
                            : Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Divider(height: 1, color: c.divider),
                                  row,
                                ],
                              );
                        if (i >= QingyaMotion.maxStaggerItems) {
                          return KeyedSubtree(key: rowKey, child: content);
                        }
                        return QingyaEntrance(
                          key: ValueKey(
                            'hist-row-$historyFilterKey|${item.machineId}|${item.agent}|${item.sessionId}',
                          ),
                          index: i,
                          offsetY: 6,
                          child: content,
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
              itemCount: hist.items.length,
              itemBuilder: (context, i) {
                final item = hist.items[i];
                final card = Padding(
                  padding: EdgeInsets.only(top: i == 0 ? 0 : 10),
                  child: _HistorySessionCard(
                    item: item,
                    onTap: () => _openSession(item),
                  ),
                );
                if (i >= QingyaMotion.maxStaggerItems) {
                  return KeyedSubtree(
                    key: ValueKey(
                      '${item.machineId}|${item.agent}|${item.sessionId}',
                    ),
                    child: card,
                  );
                }
                return QingyaEntrance(
                  key: ValueKey(
                    'hist-card-$historyFilterKey|${item.machineId}|${item.agent}|${item.sessionId}',
                  ),
                  index: i,
                  child: card,
                );
              },
            ),
          ),
        if (hist.items.isNotEmpty)
          SliverPadding(
            padding: EdgeInsets.fromLTRB(hPad, 18, hPad, 36),
            sliver: SliverToBoxAdapter(
              child: Center(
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
                                  .read(
                                    sessionHistoryRepositoryProvider.notifier,
                                  )
                                  .loadMore(),
                            ),
                            child: Text(
                              '加载更多 (${hist.items.length}/${hist.total})',
                            ),
                          )
                        : Text(
                            '共 ${hist.total} 条历史会话',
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
    this.ultraWide = false,
    required this.onTap,
  });

  final SessionHistoryItem item;
  final bool ultraWide;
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
                width: ultraWide ? 140 : 110,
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
                width: ultraWide ? 210 : 136,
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
              if (ultraWide) ...[
                const SizedBox(width: 10),
                SizedBox(
                  width: 62,
                  child: Text(
                    item.turnCount > 0 ? '${item.turnCount}' : '—',
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: item.turnCount > 0
                          ? c.textSecondary
                          : c.textTertiary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                SizedBox(
                  width: 82,
                  child: Text(
                    item.metrics.cacheHitRate != null
                        ? formatPercent(item.metrics.cacheHitRate)
                        : '—',
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: item.metrics.cacheHitRate != null
                          ? FontWeight.w500
                          : FontWeight.w400,
                      color: item.metrics.cacheHitRate != null
                          ? c.cacheRateColor(item.metrics.cacheHitRate)
                          : c.textTertiary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ),
              ],
              const SizedBox(width: 10),
              SizedBox(
                width: ultraWide ? 82 : 68,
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
                width: ultraWide ? 96 : 80,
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
                        color: c.tpsColor(item.metrics.avgTps),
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
                          fontWeight: FontWeight.w500,
                          color: c.ttftColor(item.metrics.avgTtftMs),
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: ultraWide ? 98 : 82,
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
                width: ultraWide ? 86 : 72,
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
                width: ultraWide ? 94 : 80,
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
                  const QingyaDashedDivider(),
                  const SizedBox(height: 8),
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
                                  fontWeight: FontWeight.w600,
                                  color: c.tpsColor(item.metrics.avgTps),
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                            if (item.metrics.avgTtftMs != null &&
                                item.metrics.avgTtftMs! > 0)
                              Text(
                                '首字 ${formatTtftMs(item.metrics.avgTtftMs)}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w500,
                                  color: c.ttftColor(item.metrics.avgTtftMs),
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

/// 顶栏统一风格的状态分段槽（同心小圆角 + 柔和深色选中态 + 0 数量自然降噪）。
class _SessionStatusSegment extends StatelessWidget {
  const _SessionStatusSegment({
    required this.value,
    required this.allCount,
    required this.confirmCount,
    required this.workingCount,
    required this.doneCount,
    required this.onChanged,
    this.compact = false,
  });

  final _SessionStatusFilter value;
  final int allCount;
  final int confirmCount;
  final int workingCount;
  final int doneCount;
  final ValueChanged<_SessionStatusFilter> onChanged;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final items = <(_SessionStatusFilter, String, int, Color?)>[
      (_SessionStatusFilter.all, '全部', allCount, null),
      (_SessionStatusFilter.confirm, '需确认', confirmCount, c.confirm),
      (_SessionStatusFilter.working, '工作中', workingCount, c.working),
      (_SessionStatusFilter.done, '已完成', doneCount, c.done),
    ];

    final trackBg = c.isDark
        ? Color.lerp(c.surfaceSubtle, Colors.black, 0.22)!
        : c.surfaceSubtle;
    final activeBg = c.isDark
        ? Color.lerp(c.cardElevated, Colors.white, 0.08)!
        : c.cardElevated;
    final activeBorder = c.isDark
        ? Colors.white.withValues(alpha: 0.12)
        : c.hairline;

    return Container(
      height: compact ? 34 : 32,
      padding: const EdgeInsets.all(2.5),
      decoration: BoxDecoration(
        color: trackBg,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: c.hairline, width: 0.8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (key, label, count, dotColor) in items)
            _buildSegmentItem(
              c: c,
              selected: value == key,
              label: label,
              count: count,
              dotColor: dotColor,
              activeBg: activeBg,
              activeBorder: activeBorder,
              onTap: () {
                if (value != key) {
                  qingyaHapticSelection();
                  onChanged(key);
                }
              },
            ),
        ],
      ),
    );
  }

  Widget _buildSegmentItem({
    required QingyaPalette c,
    required bool selected,
    required String label,
    required int count,
    required Color? dotColor,
    required Color activeBg,
    required Color activeBorder,
    required VoidCallback onTap,
  }) {
    final isMutedZero = !selected && count == 0 && dotColor != null;
    final itemBg = selected
        ? (dotColor != null
            ? Color.lerp(activeBg, dotColor, c.isDark ? 0.14 : 0.08)!
            : activeBg)
        : Colors.transparent;
    final itemBorder = selected
        ? (dotColor != null
            ? dotColor.withValues(alpha: c.isDark ? 0.36 : 0.28)
            : activeBorder)
        : Colors.transparent;

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 150),
        opacity: isMutedZero ? 0.56 : 1.0,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 8.5 : 9.5,
          ),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: itemBg,
            borderRadius: BorderRadius.circular(6.5),
            border: Border.all(color: itemBorder, width: 0.75),
            boxShadow: selected
                ? [
                    BoxShadow(
                      color: c.shadow,
                      blurRadius: 4,
                      offset: const Offset(0, 1),
                    ),
                  ]
                : null,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (dotColor != null) ...[
                Container(
                  width: 5.5,
                  height: 5.5,
                  decoration: BoxDecoration(
                    color: dotColor,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 5),
              ],
              Text(
                label,
                style: TextStyle(
                  fontSize: compact ? 12 : 11.5,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected ? c.textPrimary : c.textSecondary,
                  height: 1.1,
                ),
              ),
              const SizedBox(width: 4),
              Text(
                '$count',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: selected
                      ? (dotColor ?? c.textSecondary)
                      : c.textTertiary,
                  fontFeatures: kTabularFigures,
                  height: 1.1,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 点击向左平滑展开的顶栏搜索控件：收起为 34px 轻图标，展开后失焦且为空自动收回。
class _ExpandableSearchBox extends StatelessWidget {
  const _ExpandableSearchBox({
    required this.controller,
    required this.focusNode,
    required this.expanded,
    required this.expandedWidth,
    required this.hasQuery,
    required this.onOpen,
    required this.onCloseOrClear,
    required this.onChanged,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final bool expanded;
  final double expandedWidth;
  final bool hasQuery;
  final VoidCallback onOpen;
  final VoidCallback onCloseOrClear;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final disableAnim = QingyaMotion.isReduced(context);
    final duration =
        disableAnim ? Duration.zero : const Duration(milliseconds: 220);

    return AnimatedContainer(
      duration: duration,
      curve: Curves.easeOutCubic,
      width: expanded ? expandedWidth : 34,
      height: 34,
      decoration: BoxDecoration(
        color: expanded
            ? (c.isDark
                ? Color.lerp(c.surfaceSubtle, Colors.black, 0.14)!
                : c.card)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(expanded ? 9 : 17),
        border: Border.all(
          color: expanded
              ? (hasQuery
                  ? c.primary.withValues(alpha: 0.50)
                  : c.border)
              : Colors.transparent,
          width: 0.85,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: expanded
          ? OverflowBox(
              alignment: Alignment.centerRight,
              minWidth: (expandedWidth - 2).clamp(120.0, 600.0),
              maxWidth: (expandedWidth - 2).clamp(120.0, 600.0),
              child: SizedBox(
                width: (expandedWidth - 2).clamp(120.0, 600.0),
                height: 32,
                child: Row(
                  children: [
                    const SizedBox(width: 9),
                    Icon(
                      Icons.search_rounded,
                      size: 16,
                      color: hasQuery ? c.primary : c.textTertiary,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: TextField(
                        controller: controller,
                        focusNode: focusNode,
                        onChanged: onChanged,
                        textInputAction: TextInputAction.search,
                        style: TextStyle(
                          fontSize: 12.5,
                          color: c.textPrimary,
                          height: 1.2,
                        ),
                        decoration: InputDecoration(
                          hintText: '搜索实时会话',
                          hintStyle: TextStyle(
                            fontSize: 12.5,
                            color: c.textTertiary,
                          ),
                          isDense: true,
                          filled: false,
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          contentPadding: const EdgeInsets.symmetric(
                            vertical: 8,
                          ),
                        ),
                      ),
                    ),
                    IconButton(
                      onPressed: onCloseOrClear,
                      tooltip: hasQuery ? '清空搜索' : '收起搜索',
                      padding: EdgeInsets.zero,
                      visualDensity: VisualDensity.compact,
                      constraints: const BoxConstraints(
                        minWidth: 28,
                        minHeight: 28,
                      ),
                      icon: Icon(
                        Icons.close_rounded,
                        size: 15,
                        color: c.textTertiary,
                      ),
                    ),
                    const SizedBox(width: 2),
                  ],
                ),
              ),
            )
          : _CompactToolbarIconBtn(
              icon: Icons.search_rounded,
              tooltip: '搜索会话',
              active: hasQuery,
              onTap: onOpen,
            ),
    );
  }
}

/// 统一 34×34 轻量工具栏图标按钮（与状态分段槽和排序下拉同高、同圆角，不撑破移动端窄行）。
class _CompactToolbarIconBtn extends StatelessWidget {
  const _CompactToolbarIconBtn({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.active = false,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(9),
          onTap: () {
            qingyaHapticSelection();
            onTap();
          },
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: active
                      ? c.primarySoft.withValues(alpha: c.isDark ? 0.35 : 0.7)
                      : c.surfaceSubtle.withValues(alpha: 0.7),
                  borderRadius: BorderRadius.circular(9),
                  border: Border.all(
                    color: active
                        ? c.primary.withValues(alpha: 0.42)
                        : c.hairline,
                    width: 0.8,
                  ),
                ),
                child: Icon(
                  icon,
                  size: 16.5,
                  color: active ? c.primary : c.textSecondary,
                ),
              ),
              if (active)
                Positioned(
                  right: 4,
                  top: 4,
                  child: Container(
                    width: 5.5,
                    height: 5.5,
                    decoration: BoxDecoration(
                      color: c.primary,
                      shape: BoxShape.circle,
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

/// 轻量化排序下拉按钮：桌面展示“↕ 紧急度 ▾”，手机端收紧为带活跃角点的单图标触发器。
class _SessionSortMenu extends StatelessWidget {
  const _SessionSortMenu({
    required this.value,
    required this.onSelected,
    this.compact = false,
  });

  final _SessionSort value;
  final ValueChanged<_SessionSort> onSelected;
  final bool compact;

  String _label(_SessionSort s) => switch (s) {
        _SessionSort.updated => '紧急度',
        _SessionSort.usage => '消耗',
        _SessionSort.duration => '时长',
      };

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final isCustom = value != _SessionSort.updated;

    return PopupMenuButton<_SessionSort>(
      tooltip: '排序方式',
      initialValue: value,
      offset: const Offset(0, 38),
      color: c.cardElevated,
      elevation: 6,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        side: BorderSide(color: c.hairline),
      ),
      onSelected: (next) {
        if (next != value) {
          qingyaHapticSelection();
          onSelected(next);
        }
      },
      itemBuilder: (ctx) => [
        for (final opt in _SessionSort.values)
          PopupMenuItem<_SessionSort>(
            value: opt,
            height: 36,
            child: Row(
              children: [
                Icon(
                  opt == value ? Icons.check_rounded : Icons.circle_outlined,
                  size: opt == value ? 15 : 8,
                  color: opt == value ? c.primary : Colors.transparent,
                ),
                const SizedBox(width: 8),
                Text(
                  _label(opt),
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight:
                        opt == value ? FontWeight.w600 : FontWeight.w500,
                    color: opt == value ? c.textPrimary : c.textSecondary,
                  ),
                ),
              ],
            ),
          ),
      ],
      child: compact
          ? Stack(
              clipBehavior: Clip.none,
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: isCustom
                        ? c.primarySoft.withValues(alpha: c.isDark ? 0.35 : 0.7)
                        : c.surfaceSubtle.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(9),
                    border: Border.all(
                      color: isCustom
                          ? c.primary.withValues(alpha: 0.42)
                          : c.hairline,
                      width: 0.8,
                    ),
                  ),
                  child: Icon(
                    Icons.swap_vert_rounded,
                    size: 17,
                    color: isCustom ? c.primary : c.textSecondary,
                  ),
                ),
                if (isCustom)
                  Positioned(
                    right: 4,
                    top: 4,
                    child: Container(
                      width: 5.5,
                      height: 5.5,
                      decoration: BoxDecoration(
                        color: c.primary,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
              ],
            )
          : Container(
              height: 32,
              padding: const EdgeInsets.symmetric(horizontal: 9),
              decoration: BoxDecoration(
                color: isCustom
                    ? c.primarySoft.withValues(alpha: c.isDark ? 0.30 : 0.65)
                    : (c.isDark
                        ? c.surfaceSubtle.withValues(alpha: 0.65)
                        : c.surfaceSubtle),
                borderRadius: BorderRadius.circular(9),
                border: Border.all(
                  color: isCustom
                      ? c.primary.withValues(alpha: 0.42)
                      : c.hairline,
                  width: 0.8,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.swap_vert_rounded,
                    size: 14,
                    color: isCustom ? c.primary : c.textTertiary,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    _label(value),
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: isCustom ? c.textPrimary : c.textSecondary,
                      height: 1.1,
                    ),
                  ),
                  const SizedBox(width: 2),
                  Icon(
                    Icons.keyboard_arrow_down_rounded,
                    size: 15,
                    color: c.textTertiary,
                  ),
                ],
              ),
            ),
    );
  }
}

/// 宽屏实时会话无框轻芽脉搏栏：与代理页保持同一视觉韵律，紧凑汇报活跃分布、去向维度与流向/列表切换。
class _SessionsPulseBar extends StatelessWidget {
  const _SessionsPulseBar({
    required this.activeTotal,
    required this.confirmTotal,
    required this.workingTotal,
    required this.doneTotal,
    required this.visibleCount,
    required this.activeUsageTotal,
    required this.activeMachineCount,
    required this.hasAnyFilter,
    required this.canRenderFlow,
    required this.viewMode,
    required this.targetMode,
    required this.onViewModeChanged,
    required this.onTargetModeChanged,
    required this.onResetFilters,
  });

  final int activeTotal;
  final int confirmTotal;
  final int workingTotal;
  final int doneTotal;
  final int visibleCount;
  final int activeUsageTotal;
  final int activeMachineCount;
  final bool hasAnyFilter;
  final bool canRenderFlow;
  final _SessionViewMode viewMode;
  final SessionFlowTargetMode targetMode;
  final ValueChanged<_SessionViewMode> onViewModeChanged;
  final ValueChanged<SessionFlowTargetMode> onTargetModeChanged;
  final VoidCallback onResetFilters;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final dotColor = confirmTotal > 0
        ? c.confirm
        : (workingTotal > 0
            ? c.working
            : (activeTotal > 0 ? c.done : c.textTertiary));
    final breathing = confirmTotal > 0 || workingTotal > 0;

    Widget statSpan(String value, String label, {Color? valueColor}) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            value,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: valueColor ?? c.textPrimary,
              fontFeatures: kTabularFigures,
            ),
          ),
          if (label.isNotEmpty) ...[
            const SizedBox(width: 3),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                color: c.textTertiary,
              ),
            ),
          ],
        ],
      );
    }

    Widget dotSep() => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Text('·', style: TextStyle(color: c.textTertiary)),
        );

    final showFlowControls = canRenderFlow;
    final showDimControls =
        showFlowControls && viewMode == _SessionViewMode.flow;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 12,
        runSpacing: 8,
        children: [
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            runSpacing: 6,
            children: [
              QingyaBreathingDot(
                color: dotColor,
                size: 7,
                breathing: breathing,
              ),
              const SizedBox(width: 8),
              statSpan('$activeTotal', '个实时会话'),
              if (confirmTotal > 0) ...[
                dotSep(),
                statSpan('$confirmTotal', '待确认', valueColor: c.confirm),
              ],
              if (workingTotal > 0) ...[
                dotSep(),
                statSpan('$workingTotal', '工作中', valueColor: c.working),
              ],
              if (doneTotal > 0) ...[
                dotSep(),
                statSpan('$doneTotal', '已完成', valueColor: c.done),
              ],
              if (activeUsageTotal > 0) ...[
                dotSep(),
                statSpan(
                  formatTokens(activeUsageTotal, empty: '0'),
                  '累计用量',
                ),
              ],
              if (activeMachineCount > 1) ...[
                dotSep(),
                statSpan('$activeMachineCount', '台设备'),
              ],
            ],
          ),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 6,
            children: [
              if (hasAnyFilter) ...[
                Text(
                  '匹配 $visibleCount 条',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
                InkWell(
                  borderRadius: BorderRadius.circular(QingyaRadius.pill),
                  onTap: onResetFilters,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 3.5,
                    ),
                    decoration: BoxDecoration(
                      color: c.surfaceSubtle,
                      borderRadius: BorderRadius.circular(QingyaRadius.pill),
                      border: Border.all(color: c.hairline, width: 0.7),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.close_rounded,
                          size: 12,
                          color: c.textSecondary,
                        ),
                        const SizedBox(width: 3),
                        Text(
                          '重置筛选',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                            color: c.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              if (showDimControls)
                _CompactFlowSegment<SessionFlowTargetMode>(
                  value: targetMode,
                  items: const [
                    (SessionFlowTargetMode.model, '按模型'),
                    (SessionFlowTargetMode.project, '按项目'),
                    (SessionFlowTargetMode.machine, '按设备'),
                  ],
                  onChanged: onTargetModeChanged,
                ),
              if (showFlowControls)
                _CompactFlowSegment<_SessionViewMode>(
                  value: viewMode,
                  items: const [
                    (_SessionViewMode.flow, '流向'),
                    (_SessionViewMode.grid, '列表'),
                  ],
                  onChanged: onViewModeChanged,
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _CompactFlowSegment<T> extends StatelessWidget {
  const _CompactFlowSegment({
    required this.value,
    required this.items,
    required this.onChanged,
  });

  final T value;
  final List<(T, String)> items;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final trackBg = c.isDark
        ? Color.lerp(c.surfaceSubtle, Colors.black, 0.22)!
        : c.surfaceSubtle;
    final activeBg = c.isDark
        ? Color.lerp(c.cardElevated, Colors.white, 0.08)!
        : c.cardElevated;

    return Container(
      height: 28,
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: trackBg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: c.hairline, width: 0.75),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (key, label) in items)
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {
                if (value != key) {
                  qingyaHapticSelection();
                  onChanged(key);
                }
              },
              child: AnimatedContainer(
                duration: QingyaMotion.duration(context, QingyaMotion.fast),
                curve: QingyaMotion.enterCurve,
                padding: const EdgeInsets.symmetric(horizontal: 8.5),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: value == key ? activeBg : Colors.transparent,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(
                    color: value == key
                        ? (c.isDark
                            ? Colors.white.withValues(alpha: 0.12)
                            : c.hairline)
                        : Colors.transparent,
                    width: 0.7,
                  ),
                ),
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight:
                        value == key ? FontWeight.w600 : FontWeight.w500,
                    color: value == key ? c.textPrimary : c.textSecondary,
                    height: 1.0,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
