import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models.dart';
import '../api/rest_client.dart';
import '../prefs/active_connection.dart';
import '../prefs/settings_store.dart';
import 'live_refresh_coordinator.dart';
import 'session_history_repository.dart';
import 'status_repository.dart';
import 'usage_cache.dart';

enum UsageRangePreset { today, day1, day7, day30, all, custom }

class UsageQueryState {
  const UsageQueryState({
    this.preset = UsageRangePreset.today,
    this.customFrom,
    this.customTo,
    this.machineId,
    this.agent,
    this.groupBy = 'model',
  });

  final UsageRangePreset preset;
  final DateTime? customFrom;
  final DateTime? customTo;
  final String? machineId;
  final String? agent;
  final String groupBy;

  UsageQueryState copyWith({
    UsageRangePreset? preset,
    DateTime? customFrom,
    DateTime? customTo,
    String? machineId,
    bool clearMachine = false,
    String? agent,
    bool clearAgent = false,
    String? groupBy,
  }) {
    return UsageQueryState(
      preset: preset ?? this.preset,
      customFrom: customFrom ?? this.customFrom,
      customTo: customTo ?? this.customTo,
      machineId: clearMachine ? null : (machineId ?? this.machineId),
      agent: clearAgent ? null : (agent ?? this.agent),
      groupBy: groupBy ?? this.groupBy,
    );
  }

  /// API / 汇总时间窗（本地时区）。
  (DateTime, DateTime) window([DateTime? now]) {
    final n = now ?? DateTime.now();
    switch (preset) {
      case UsageRangePreset.today:
        final start = DateTime(n.year, n.month, n.day);
        return (start, n);
      case UsageRangePreset.day1:
        return (n.subtract(const Duration(hours: 24)), n);
      case UsageRangePreset.day7:
        return (n.subtract(const Duration(days: 7)), n);
      case UsageRangePreset.day30:
        return (n.subtract(const Duration(days: 30)), n);
      case UsageRangePreset.all:
        return (DateTime(2024, 1, 1), n);
      case UsageRangePreset.custom:
        final from = customFrom ?? DateTime(n.year, n.month, n.day);
        final to = customTo ?? n;
        return (from, to.isBefore(from) ? from : to);
    }
  }

  (DateTime, DateTime) trendWindow([DateTime? now]) => window(now);

  /// 与当前时间窗等长且同节奏对齐的上一周期（用于环比与异动对比；全量范围返回 null）。
  (DateTime, DateTime)? previousWindow([DateTime? now]) {
    if (preset == UsageRangePreset.all) return null;
    final n = now ?? DateTime.now();
    final (from, to) = window(n);
    if (preset == UsageRangePreset.today) {
      final prevFrom = from.subtract(const Duration(days: 1));
      final elapsed = to.difference(from);
      return (prevFrom, prevFrom.add(elapsed));
    }
    final span = to.difference(from);
    if (span.inSeconds <= 0) return null;
    return (from.subtract(span), from);
  }

  List<DateTime> trendSlots([DateTime? now]) {
    final n = now ?? DateTime.now();
    if (trendByHourAt(n)) {
      if (preset == UsageRangePreset.custom) {
        final (from, to) = window(n);
        final start = DateTime(from.year, from.month, from.day, from.hour);
        final end = DateTime(to.year, to.month, to.day, to.hour);
        final out = <DateTime>[];
        var t = start;
        while (!t.isAfter(end) && out.length < 48) {
          out.add(t);
          t = t.add(const Duration(hours: 1));
        }
        return out.isEmpty ? [start] : out;
      }
      final end = DateTime(n.year, n.month, n.day, n.hour);
      if (preset == UsageRangePreset.today) {
        final start = DateTime(n.year, n.month, n.day);
        final out = <DateTime>[];
        var t = start;
        while (!t.isAfter(end)) {
          out.add(t);
          t = t.add(const Duration(hours: 1));
        }
        return out;
      }
      final start = end.subtract(const Duration(hours: 23));
      return [
        for (var i = 0; i < 24; i++) start.add(Duration(hours: i)),
      ];
    }
    final (from, to) = window(n);
    final start = DateTime(from.year, from.month, from.day);
    final end = DateTime(to.year, to.month, to.day);
    if (preset == UsageRangePreset.all) {
      return _evenBucketStarts(start, end, 20);
    }
    final out = <DateTime>[];
    var t = start;
    while (!t.isAfter(end) && out.length < 90) {
      out.add(t);
      t = t.add(const Duration(days: 1));
    }
    return out;
  }

  static List<DateTime> _evenBucketStarts(
    DateTime start,
    DateTime end,
    int buckets,
  ) {
    if (buckets <= 1) return [start];
    final totalDays = end.difference(start).inDays + 1;
    if (totalDays <= 0) return [start];
    if (totalDays <= buckets) {
      return [
        for (var i = 0; i < totalDays; i++) start.add(Duration(days: i)),
      ];
    }
    return [
      for (var i = 0; i < buckets; i++)
        start.add(Duration(days: (i * totalDays / buckets).floor())),
    ];
  }

  bool get trendBucketed => preset == UsageRangePreset.all && !trendByHour;

  bool trendByHourAt([DateTime? now]) {
    final (from, to) = window(now);
    return !to.difference(from).isNegative &&
        to.difference(from) <= const Duration(hours: 24);
  }

  bool get trendByHour => trendByHourAt();

  String get trendGroupBy => trendByHour ? 'hour' : 'day';
  String get agentTrendGroupBy => trendByHour ? 'hour_agent' : 'day_agent';

  String stackTrendGroupBy(UsageTrendStackDimension dim) {
    final prefix = trendByHour ? 'hour' : 'day';
    return switch (dim) {
      UsageTrendStackDimension.agent => '${prefix}_agent',
      UsageTrendStackDimension.model => '${prefix}_model',
      UsageTrendStackDimension.project => '${prefix}_project',
      UsageTrendStackDimension.machine => '${prefix}_machine',
    };
  }

  /// 稳定的缓存维度键：按本地日期隔离「今日」缓存，避免跨天串用旧数据。
  String get cacheRangeKey => cacheRangeKeyAt(DateTime.now());

  String cacheRangeKeyAt(DateTime now) {
    if (preset == UsageRangePreset.today) {
      final day =
          '${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
      return 'today:$day';
    }
    if (preset == UsageRangePreset.custom) {
      return 'custom:${customFrom?.toIso8601String() ?? ''}_${customTo?.toIso8601String() ?? ''}';
    }
    return preset.name;
  }
}

class UsageSnapshot {
  const UsageSnapshot({
    this.query = const UsageQueryState(),
    this.summary,
    this.previousSummary,
    this.breakdown,
    this.previousBreakdown,
    this.modelBreakdown,
    this.agentBreakdown,
    this.projectBreakdown,
    this.machineBreakdown,
    this.trend,
    this.agentTrend,
    this.stackTrends = const {},
    this.loadingStackDimension,
    this.heatmap,
    this.rhythmHourly,
    this.availableAgents = const [],
    this.loading = false,
    this.fromCache = false,
    this.error,
  });

  final UsageQueryState query;
  final UsageSummary? summary;
  final UsageSummary? previousSummary;
  final UsageBreakdown? breakdown;
  final UsageBreakdown? previousBreakdown;
  final UsageBreakdown? modelBreakdown;
  final UsageBreakdown? agentBreakdown;
  final UsageBreakdown? projectBreakdown;
  final UsageBreakdown? machineBreakdown;
  final UsageBreakdown? trend;

  /// 按时间桶 × 代理分色堆叠数据（hour_agent / day_agent）。
  final UsageBreakdown? agentTrend;

  /// 按模型/项目/设备按需拉取并按当前查询范围缓存的堆叠数据（agent 复用 agentTrend）。
  final Map<UsageTrendStackDimension, UsageBreakdown> stackTrends;

  /// 当前正在按需拉取的堆叠维度（仅控制趋势卡内轻量加载态，不触发整页骨架）。
  final UsageTrendStackDimension? loadingStackDimension;

  /// 近 24 周按日用量（活跃日历热力图）。
  final UsageBreakdown? heatmap;

  /// 近 14 天按小时用量（7×24 工作节律矩阵）。
  final UsageBreakdown? rhythmHourly;

  /// 当前设备近 24 周实际出现过的渠道列表（按用量降序，用于动态渠道筛选）。
  final List<String> availableAgents;
  final bool loading;
  final bool fromCache;
  final String? error;

  UsageBreakdown? stackTrendFor(UsageTrendStackDimension dim) =>
      dim == UsageTrendStackDimension.agent ? agentTrend : stackTrends[dim];

  UsageSnapshot copyWith({
    UsageQueryState? query,
    UsageSummary? summary,
    UsageSummary? previousSummary,
    bool clearPreviousSummary = false,
    UsageBreakdown? breakdown,
    UsageBreakdown? previousBreakdown,
    bool clearPreviousBreakdown = false,
    UsageBreakdown? modelBreakdown,
    UsageBreakdown? agentBreakdown,
    UsageBreakdown? projectBreakdown,
    UsageBreakdown? machineBreakdown,
    UsageBreakdown? trend,
    UsageBreakdown? agentTrend,
    Map<UsageTrendStackDimension, UsageBreakdown>? stackTrends,
    bool clearStackTrends = false,
    UsageTrendStackDimension? loadingStackDimension,
    bool clearLoadingStackDimension = false,
    UsageBreakdown? heatmap,
    UsageBreakdown? rhythmHourly,
    List<String>? availableAgents,
    bool? loading,
    bool? fromCache,
    String? error,
    bool clearError = false,
    bool clearData = false,
  }) {
    return UsageSnapshot(
      query: query ?? this.query,
      summary: clearData ? null : (summary ?? this.summary),
      previousSummary: clearData || clearPreviousSummary
          ? null
          : (previousSummary ?? this.previousSummary),
      breakdown: clearData ? null : (breakdown ?? this.breakdown),
      previousBreakdown: clearData || clearPreviousBreakdown
          ? null
          : (previousBreakdown ?? this.previousBreakdown),
      modelBreakdown: clearData ? null : (modelBreakdown ?? this.modelBreakdown),
      agentBreakdown: clearData ? null : (agentBreakdown ?? this.agentBreakdown),
      projectBreakdown:
          clearData ? null : (projectBreakdown ?? this.projectBreakdown),
      machineBreakdown:
          clearData ? null : (machineBreakdown ?? this.machineBreakdown),
      trend: clearData ? null : (trend ?? this.trend),
      agentTrend: clearData ? null : (agentTrend ?? this.agentTrend),
      stackTrends: clearData || clearStackTrends
          ? const {}
          : (stackTrends ?? this.stackTrends),
      loadingStackDimension: clearData || clearLoadingStackDimension
          ? null
          : (loadingStackDimension ?? this.loadingStackDimension),
      heatmap: clearData ? null : (heatmap ?? this.heatmap),
      rhythmHourly: clearData ? null : (rhythmHourly ?? this.rhythmHourly),
      availableAgents:
          clearData ? const [] : (availableAgents ?? this.availableAgents),
      loading: loading ?? this.loading,
      fromCache: fromCache ?? this.fromCache,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

/// 用量页定时自动刷新周期（默认关闭，离开页面后自动失效）。
final usageAutoRefreshProvider = StateProvider<PageAutoRefreshInterval>(
  (ref) => PageAutoRefreshInterval.off,
);

/// 用量页是否有未拉取的新用量（仅驱动顶栏小圆点提示，不重建图表区）。
final usageHasPendingUpdatesProvider = StateProvider<bool>((ref) => false);

/// 总览页定时自动刷新周期（默认关闭，离开页面后自动失效）。
final overviewAutoRefreshProvider = StateProvider<PageAutoRefreshInterval>(
  (ref) => PageAutoRefreshInterval.off,
);

/// 总览页是否有未拉取的新用量（仅驱动顶栏小圆点提示，不重建卡片区）。
final overviewHasPendingUpdatesProvider = StateProvider<bool>((ref) => false);

class UsageRepository extends StateNotifier<UsageSnapshot> {
  UsageRepository(
    this._ref, {
    RestClient Function(String baseUrl, String apiKey)? clientFactory,
    Duration liveDebounce = const Duration(milliseconds: 1800),
    Duration? liveMinInterval,
    Duration fallbackPollInterval = const Duration(seconds: 60),
  })  : _clientFactory = clientFactory ?? _defaultRestClient,
        _liveGate = LiveRefreshGate(
          debounce: liveDebounce,
          minInterval: liveMinInterval ??
              (liveDebounce < const Duration(milliseconds: 250)
                  ? liveDebounce
                  : const Duration(seconds: 8)),
        ),
        super(const UsageSnapshot()) {
    _ref.listen<ActiveConnection>(activeConnectionProvider, (prev, next) {
      if (prev?.endpointKey != next.endpointKey) {
        final hadData = state.summary != null || state.breakdown != null;
        final wasLoading = state.loading;
        _reqSeq++;
        _inFlightNonSilent = false;
        _resetScopes();
        _liveGate.cancelPending();
        _cancelPendingCacheWrite();
        _setPendingUpdates(false);
        UiInteractionGate.instance.cancelPending('usage_silent');
        // 切换模式或端点时立即清空旧环境统计数据与设备筛选，避免跨模式串数。
        state = UsageSnapshot(
          query: state.query.copyWith(clearMachine: true),
        );
        if (_pageVisible || hadData || wasLoading) {
          unawaited(refresh(forceNetwork: true));
        } else {
          _dirtyWhileHidden = true;
        }
      }
    });
    _ref.listen<int>(
      statusRepositoryProvider.select((s) => s.machineDeletedSeq),
      (prev, next) {
        if (next != prev && next > 0) {
          final mid = _ref.read(statusRepositoryProvider).lastDeletedMachineId;
          unawaited(onMachineDeleted(mid));
        }
      },
    );
    _ref.listen<UsageUpdateSignal>(
      usageUpdateSignalProvider,
      (prev, next) {
        if (next.seq != prev?.seq && next.seq > 0) {
          onUsageUpdated(
            machineId: next.machineId,
            agents: next.agents,
            accepted: next.accepted,
          );
        }
      },
    );
  }

  static RestClient _defaultRestClient(String baseUrl, String apiKey) =>
      RestClient(baseUrl: baseUrl, apiKey: apiKey);

  final Ref _ref;
  final RestClient Function(String baseUrl, String apiKey) _clientFactory;
  final LiveRefreshGate _liveGate;

  int _reqSeq = 0;
  bool _inFlightNonSilent = false;
  bool _pageVisible = false;
  bool _dirtyWhileHidden = false;
  PageAutoRefreshInterval _autoRefreshInterval = PageAutoRefreshInterval.off;
  Timer? _pollTimer;
  Timer? _cacheWriteTimer;
  String? _pendingCacheKey;
  CachedUsage? _pendingCacheData;

  static const _freshCacheWindow = Duration(seconds: 45);
  static const _auxReuseWindow = Duration(minutes: 5);
  static const _liveAuxReuseWindow = Duration(seconds: 60);
  static const _silentCacheWriteDelay = Duration(seconds: 15);

  String? _lastRangeScope;
  DateTime? _rangeLoadedAt;
  DateTime? _lastLiveUpdateAt;
  String? _lastPrevScope;
  DateTime? _prevLoadedAt;
  String? _lastHeatmapScope;
  DateTime? _heatmapLoadedAt;
  String? _lastRhythmScope;
  DateTime? _rhythmLoadedAt;
  String? _lastAgentsScope;
  DateTime? _agentsLoadedAt;
  String? _stackTrendsScope;
  int _stackReqSeq = 0;
  UsageTrendStackDimension? _activeNonAgentStackDim;

  ActiveConnection get _conn => _ref.read(activeConnectionProvider);
  PageAutoRefreshInterval get autoRefreshInterval => _autoRefreshInterval;

  UsageDiskCache get _cache =>
      UsageDiskCache(_ref.read(sharedPrefsProvider));

  void _setPendingUpdates(bool value) {
    if (!mounted) return;
    try {
      final ctrl = _ref.read(usageHasPendingUpdatesProvider.notifier);
      if (ctrl.state != value) {
        ctrl.state = value;
      }
    } catch (_) {}
  }

  void _syncAutoRefreshProvider(PageAutoRefreshInterval value) {
    if (!mounted) return;
    try {
      final ctrl = _ref.read(usageAutoRefreshProvider.notifier);
      if (ctrl.state != value) {
        ctrl.state = value;
      }
    } catch (_) {}
  }

  void _resetScopes() {
    _lastRangeScope = null;
    _rangeLoadedAt = null;
    _lastPrevScope = null;
    _prevLoadedAt = null;
    _lastHeatmapScope = null;
    _heatmapLoadedAt = null;
    _lastRhythmScope = null;
    _rhythmLoadedAt = null;
    _lastAgentsScope = null;
    _agentsLoadedAt = null;
    _stackTrendsScope = null;
    _stackReqSeq++;
  }

  String _rangeScopeFor(ActiveConnection c, UsageQueryState q, DateTime now) {
    final rangeKey = q.cacheRangeKeyAt(now);
    return '${c.cacheScope}|$rangeKey|${q.machineId ?? ''}|${q.agent ?? ''}|${q.trendGroupBy}';
  }

  /// 同步趋势图当前激活的堆叠维度：切回单曲线/柱状或按渠道时停止自动跟刷；选到模型/项目/设备时按需拉取并按当前查询范围缓存。
  Future<void> setActiveStackDimension(UsageTrendStackDimension? dim) async {
    final nonAgent =
        (dim == null || dim == UsageTrendStackDimension.agent) ? null : dim;
    _activeNonAgentStackDim = nonAgent;
    if (nonAgent == null) {
      if (state.loadingStackDimension != null) {
        state = state.copyWith(clearLoadingStackDimension: true);
      }
      return;
    }
    await loadStackTrend(nonAgent);
  }

  /// 按需拉取模型/项目/设备维度的按日/按小时堆叠数据（同一查询范围命中缓存时直接复用，不触发整页骨架）。
  Future<void> loadStackTrend(
    UsageTrendStackDimension dim, {
    bool force = false,
  }) async {
    if (dim == UsageTrendStackDimension.agent) {
      if (state.loadingStackDimension != null) {
        state = state.copyWith(clearLoadingStackDimension: true);
      }
      return;
    }
    final c = _conn;
    final now = DateTime.now();
    final q = state.query;
    final rangeScope = _rangeScopeFor(c, q, now);
    final (trendFrom, trendTo) = q.trendWindow(now);

    if (!force &&
        _stackTrendsScope == rangeScope &&
        state.stackTrends.containsKey(dim)) {
      if (state.loadingStackDimension != null) {
        state = state.copyWith(clearLoadingStackDimension: true);
      }
      return;
    }

    if (c.demoMode) {
      final demoBd = _demoStackTrend(
        dim,
        trendFrom,
        trendTo,
        byHour: q.trendByHour,
      );
      final nextMap = Map<UsageTrendStackDimension, UsageBreakdown>.of(
        _stackTrendsScope == rangeScope ? state.stackTrends : const {},
      )..[dim] = demoBd;
      _stackTrendsScope = rangeScope;
      state = state.copyWith(
        stackTrends: nextMap,
        clearLoadingStackDimension: true,
      );
      return;
    }

    if (!c.canRequestApi) return;

    final stackSeq = ++_stackReqSeq;
    final expectedMainSeq = _reqSeq;
    state = state.copyWith(loadingStackDimension: dim);

    try {
      final client = _clientFactory(c.baseUrl, c.apiKey);
      final bd = await client.fetchUsageBreakdown(
        from: trendFrom,
        to: trendTo,
        groupBy: q.stackTrendGroupBy(dim),
        machineId: q.machineId,
        agent: q.agent,
      );
      if (!mounted || stackSeq != _stackReqSeq || expectedMainSeq != _reqSeq) {
        return;
      }
      final nextMap = Map<UsageTrendStackDimension, UsageBreakdown>.of(
        _stackTrendsScope == rangeScope ? state.stackTrends : const {},
      )..[dim] = bd;
      _stackTrendsScope = rangeScope;
      state = state.copyWith(
        stackTrends: nextMap,
        clearLoadingStackDimension: true,
      );
    } catch (_) {
      if (!mounted || stackSeq != _stackReqSeq) return;
      state = state.copyWith(clearLoadingStackDimension: true);
    }
  }

  void _cancelPendingCacheWrite() {
    _cacheWriteTimer?.cancel();
    _cacheWriteTimer = null;
    _pendingCacheKey = null;
    _pendingCacheData = null;
  }

  void _scheduleCacheWrite(String key, CachedUsage data) {
    _pendingCacheKey = key;
    _pendingCacheData = data;
    _cacheWriteTimer?.cancel();
    _cacheWriteTimer = Timer(_silentCacheWriteDelay, _flushPendingCacheWrite);
  }

  void _flushPendingCacheWrite() {
    _cacheWriteTimer?.cancel();
    _cacheWriteTimer = null;
    final key = _pendingCacheKey;
    final data = _pendingCacheData;
    _pendingCacheKey = null;
    _pendingCacheData = null;
    if (key == null || data == null || !mounted) return;
    unawaited(_cache.write(key, data));
  }

  /// 开启或关闭用量页定时自动刷新；仅在页面可见期间生效，离开页面自动重置为关闭。
  void setAutoRefresh(
    PageAutoRefreshInterval interval, {
    Duration? intervalOverrideForTest,
  }) {
    _autoRefreshInterval = interval;
    _syncAutoRefreshProvider(interval);
    _pollTimer?.cancel();
    _pollTimer = null;
    final period = intervalOverrideForTest ?? interval.duration;
    if (!_pageVisible || !interval.isEnabled || period == null) return;
    _pollTimer = Timer.periodic(period, (_) {
      if (!mounted || !_pageVisible || !_autoRefreshInterval.isEnabled) return;
      final c = _conn;
      if (!c.canRequestApi) return;
      if (state.query.preset == UsageRangePreset.custom) return;
      unawaited(refresh(silent: true));
    });
  }

  @override
  void dispose() {
    _liveGate.dispose();
    _pollTimer?.cancel();
    _cancelPendingCacheWrite();
    UiInteractionGate.instance.cancelPending('usage_silent');
    super.dispose();
  }

  /// 同步用量页可见状态：离开页面时立即停掉定时自动刷新并失效重置；回到页面按需加载一次。
  void setPageVisible(bool visible) {
    if (_pageVisible == visible) return;
    _pageVisible = visible;
    if (!visible) {
      _liveGate.cancelPending();
      _pollTimer?.cancel();
      _pollTimer = null;
      if (_autoRefreshInterval != PageAutoRefreshInterval.off) {
        _autoRefreshInterval = PageAutoRefreshInterval.off;
        _syncAutoRefreshProvider(PageAutoRefreshInterval.off);
      }
      _flushPendingCacheWrite();
      return;
    }
    final c = _conn;
    if (!c.canRequestApi) return;
    final hasPending = _ref.read(usageHasPendingUpdatesProvider);
    final needLoad = state.summary == null || _dirtyWhileHidden || hasPending;
    if (!_inFlightNonSilent && !_liveGate.isInFlight && needLoad) {
      _dirtyWhileHidden = false;
      unawaited(refresh(silent: state.summary != null));
    }
  }

  /// 应用从后台回到前台时：若已开启定时刷新或期间有待更新，按需刷新一次。
  void onAppResumed() {
    final c = _conn;
    if (!c.canRequestApi) return;
    if (state.query.preset == UsageRangePreset.custom) return;
    if (!_pageVisible) {
      _dirtyWhileHidden = true;
      return;
    }
    if (_autoRefreshInterval.isEnabled ||
        _dirtyWhileHidden ||
        _ref.read(usageHasPendingUpdatesProvider)) {
      _dirtyWhileHidden = false;
      unawaited(refresh(silent: state.summary != null));
    }
  }

  /// 接收 WebSocket 推送的 usage_updated 事件：统计页不自动拉接口重绘，仅记录脏态或亮起顶栏刷新提示点。
  void onUsageUpdated({
    required String machineId,
    List<String> agents = const [],
    int accepted = 1,
  }) {
    final c = _conn;
    if (!c.canRequestApi) return;
    final q = state.query;
    // 自定义历史区间属于静态时间窗，不提示刷新。
    if (q.preset == UsageRangePreset.custom) return;
    if ((q.machineId ?? '').isNotEmpty &&
        machineId.isNotEmpty &&
        q.machineId != machineId) {
      return;
    }
    if ((q.agent ?? '').isNotEmpty &&
        agents.isNotEmpty &&
        !agents.contains(q.agent!.trim().toLowerCase())) {
      return;
    }
    _lastLiveUpdateAt = DateTime.now();
    if (!_pageVisible) {
      _dirtyWhileHidden = true;
      return;
    }
    _setPendingUpdates(true);
  }

  Future<void> setQuery(UsageQueryState query) async {
    state = state.copyWith(query: query);
    await refresh();
  }

  /// 设备被删除后清除本地磁盘缓存、重置失效筛选并强制拉取最新统计。
  Future<void> onMachineDeleted(String machineId) async {
    _cancelPendingCacheWrite();
    await _cache.clearAll();
    _resetScopes();
    _liveGate.cancelPending();
    UiInteractionGate.instance.cancelPending('usage_silent');
    final nextQuery = state.query.machineId == machineId
        ? state.query.copyWith(clearMachine: true)
        : state.query;
    final hadData = state.summary != null || state.breakdown != null;
    state = state.copyWith(query: nextQuery, clearData: true);
    if (hadData || _conn.canRequestApi || _conn.demoMode) {
      await refresh(forceNetwork: true);
    }
  }

  Future<void> refresh({
    bool forceNetwork = false,
    bool silent = false,
  }) async {
    final c = _conn;
    if (!c.demoMode && !c.canRequestApi) {
      _reqSeq++;
      _inFlightNonSilent = false;
      state = UsageSnapshot(
        query: state.query,
        loading: c.isLocalMode && c.isStarting,
        error: c.isLocalMode ? c.error : null,
      );
      return;
    }
    // 主动切换筛选或手动刷新进行中时，暂缓静默自动刷新并记脏，避免打断当前请求。
    if (silent && _inFlightNonSilent) {
      _dirtyWhileHidden = true;
      return;
    }
    // 静默自动刷新采用单飞闸门，防止上一轮请求尚未返回时重叠发起下一轮十余个并发请求。
    var acquiredSilentGate = false;
    if (silent) {
      if (!_liveGate.tryBegin()) {
        return;
      }
      acquiredSilentGate = true;
    } else {
      _liveGate.cancelPending();
      UiInteractionGate.instance.cancelPending('usage_silent');
      _inFlightNonSilent = true;
    }

    final seq = ++_reqSeq;
    _dirtyWhileHidden = false;
    final nowStart = DateTime.now();
    final q = state.query;
    final (from, to) = q.window(nowStart);
    final (trendFrom, trendTo) = q.trendWindow(nowStart);
    final cacheScope = c.cacheScope;
    final rangeKey = q.cacheRangeKeyAt(nowStart);
    final rangeScope =
        '$cacheScope|$rangeKey|${q.machineId ?? ''}|${q.agent ?? ''}|${q.trendGroupBy}';
    final heatmapScope = '$cacheScope|${q.machineId ?? ''}|${q.agent ?? ''}';
    final agentsScope = '$cacheScope|${q.machineId ?? ''}';

    final cacheKey = _cache.key(
      baseUrl: cacheScope,
      mode: c.mode.storageValue,
      from: rangeKey,
      to: '',
      machineId: q.machineId,
      agent: q.agent,
      groupBy: '${q.groupBy}|${q.trendGroupBy}',
    );

    final sameLiveScope =
        _lastRangeScope == rangeScope && state.summary != null;
    final bypassCache = forceNetwork || silent;

    try {
      // 仅在切换查询范围或内存尚无数据时才读取磁盘缓存；
      // 同范围下（例如仅切换周期异动维度）绝不用旧缓存回退覆盖内存中更新的总用量。
      if (!bypassCache && !c.demoMode && !sameLiveScope) {
        final cached = _cache.read(cacheKey);
        if (cached != null) {
          final age = nowStart.difference(cached.savedAt);
          final invalidatedByLive = _lastLiveUpdateAt != null &&
              !cached.savedAt.isAfter(_lastLiveUpdateAt!);
          final invalidateStacks = _stackTrendsScope != rangeScope;
          state = state.copyWith(
            loading: !cached.isComplete,
            fromCache: true,
            summary: cached.summary,
            previousSummary: cached.previousSummary,
            clearPreviousSummary: cached.previousSummary == null,
            breakdown: cached.breakdown,
            previousBreakdown: cached.previousBreakdown,
            clearPreviousBreakdown: cached.previousBreakdown == null,
            modelBreakdown: cached.modelBreakdown ?? state.modelBreakdown,
            agentBreakdown: cached.agentBreakdown ?? state.agentBreakdown,
            projectBreakdown: cached.projectBreakdown ?? state.projectBreakdown,
            machineBreakdown: cached.machineBreakdown ?? state.machineBreakdown,
            trend: cached.trend,
            agentTrend: cached.agentTrend,
            clearStackTrends: invalidateStacks,
            clearLoadingStackDimension: invalidateStacks,
            heatmap: cached.heatmap ?? state.heatmap,
            rhythmHourly: cached.rhythmHourly ?? state.rhythmHourly,
            availableAgents: cached.availableAgents.isNotEmpty
                ? cached.availableAgents
                : state.availableAgents,
            clearError: true,
          );
          if (invalidateStacks) {
            _stackTrendsScope = rangeScope;
          }
          if (cached.heatmap != null) {
            _lastHeatmapScope = heatmapScope;
            _heatmapLoadedAt = cached.savedAt;
          }
          if (cached.rhythmHourly != null) {
            _lastRhythmScope = heatmapScope;
            _rhythmLoadedAt = cached.savedAt;
          }
          if (cached.availableAgents.isNotEmpty) {
            _lastAgentsScope = agentsScope;
            _agentsLoadedAt = cached.savedAt;
          }
          // 仅当缓存完整、未受新实时上报失效且在 45 秒内时直接复用。
          if (cached.isComplete &&
              !invalidatedByLive &&
              age <= _freshCacheWindow) {
            _lastRangeScope = rangeScope;
            _rangeLoadedAt = cached.savedAt;
            if (_activeNonAgentStackDim != null) {
              unawaited(loadStackTrend(_activeNonAgentStackDim!));
            }
            return;
          }
        } else {
          state = state.copyWith(loading: true, clearError: true);
        }
      } else if (!silent) {
        state = state.copyWith(loading: true, clearError: true);
      }

      if (c.demoMode) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        if (seq != _reqSeq || !mounted) return;
        final prevWin = q.previousWindow(nowStart);
        _lastRangeScope = rangeScope;
        _rangeLoadedAt = DateTime.now();
        final demoStacks = <UsageTrendStackDimension, UsageBreakdown>{
          if (_activeNonAgentStackDim != null)
            _activeNonAgentStackDim!: _demoStackTrend(
              _activeNonAgentStackDim!,
              trendFrom,
              trendTo,
              byHour: q.trendByHour,
            ),
        };
        _stackTrendsScope = rangeScope;
        state = state.copyWith(
          loading: false,
          fromCache: false,
          summary: _demoSummary(from, to),
          previousSummary: prevWin == null
              ? null
              : _demoPreviousSummary(prevWin.$1, prevWin.$2),
          clearPreviousSummary: prevWin == null,
          breakdown: _demoBreakdown(from, to, q.groupBy),
          previousBreakdown: prevWin == null
              ? null
              : _demoPreviousBreakdown(prevWin.$1, prevWin.$2, q.groupBy),
          clearPreviousBreakdown: prevWin == null,
          modelBreakdown: _demoBreakdown(from, to, 'model'),
          agentBreakdown: _demoBreakdown(from, to, 'agent'),
          projectBreakdown: _demoBreakdown(from, to, 'project'),
          machineBreakdown: _demoBreakdown(from, to, 'machine'),
          trend: _demoTrend(trendFrom, trendTo, byHour: q.trendByHour),
          agentTrend:
              _demoAgentTrend(trendFrom, trendTo, byHour: q.trendByHour),
          stackTrends: demoStacks,
          clearLoadingStackDimension: true,
          heatmap: _demoHeatmap(),
          rhythmHourly: _demoRhythmHourly(),
          availableAgents: const [
            'claude',
            'codex',
            'opencode',
            'gemini',
            'dsh',
            'pi',
          ],
          clearError: true,
        );
        return;
      }

      final client = _clientFactory(c.baseUrl, c.apiKey);
      final n = DateTime.now();
      final prevWin = q.previousWindow(n);

      // 情况 1：仅切换了异动对比维度，且当前内存中的同范围数据在 45 秒新鲜窗口内且未收到新上报时，复用总览与四维排行。
      final hasAllRichDims = state.modelBreakdown != null &&
          state.agentBreakdown != null &&
          state.projectBreakdown != null &&
          state.machineBreakdown != null &&
          state.rhythmHourly != null;
      final rangeIsFresh = _rangeLoadedAt != null &&
          n.difference(_rangeLoadedAt!) <= _freshCacheWindow &&
          (_lastLiveUpdateAt == null ||
              _rangeLoadedAt!.isAfter(_lastLiveUpdateAt!));
      final onlyBreakdownChanged = !bypassCache &&
          sameLiveScope &&
          rangeIsFresh &&
          state.trend != null &&
          hasAllRichDims;
      if (onlyBreakdownChanged) {
        final pair = await Future.wait<UsageBreakdown?>([
          client.fetchUsageBreakdown(
            from: from,
            to: to,
            groupBy: q.groupBy,
            machineId: q.machineId,
            agent: q.agent,
          ),
          prevWin == null
              ? Future<UsageBreakdown?>.value(null)
              : client
                  .fetchUsageBreakdown(
                    from: prevWin.$1,
                    to: prevWin.$2,
                    groupBy: q.groupBy,
                    machineId: q.machineId,
                    agent: q.agent,
                  )
                  .catchError((_) => UsageBreakdown(
                        from: prevWin.$1,
                        to: prevWin.$2,
                        groupBy: q.groupBy,
                        groups: const [],
                      )),
        ]);
        if (seq != _reqSeq || !mounted) return;
        final breakdown = pair[0]!;
        final prevBreakdown = pair[1];
        state = state.copyWith(
          loading: false,
          fromCache: false,
          breakdown: breakdown,
          previousBreakdown: prevBreakdown,
          clearPreviousBreakdown: prevBreakdown == null,
          modelBreakdown: q.groupBy == 'model' ? breakdown : null,
          agentBreakdown: q.groupBy == 'agent' ? breakdown : null,
          projectBreakdown: q.groupBy == 'project' ? breakdown : null,
          machineBreakdown: q.groupBy == 'machine' ? breakdown : null,
          clearError: true,
        );
        await _cache.write(
          cacheKey,
          CachedUsage(
            savedAt: _rangeLoadedAt ?? n,
            summary: state.summary!,
            previousSummary: state.previousSummary,
            breakdown: breakdown,
            previousBreakdown: prevBreakdown,
            modelBreakdown: state.modelBreakdown,
            agentBreakdown: state.agentBreakdown,
            projectBreakdown: state.projectBreakdown,
            machineBreakdown: state.machineBreakdown,
            trend: state.trend!,
            agentTrend: state.agentTrend,
            heatmap: state.heatmap,
            rhythmHourly: state.rhythmHourly,
            availableAgents: state.availableAgents,
          ),
        );
        return;
      }

      // 情况 2：按需并发请求，重型辅助视图与上一周期基线在复用窗口内减少重复拉取。
      final auxWindow = silent ? _liveAuxReuseWindow : _auxReuseWindow;
      final prevScope = '$rangeScope|${q.groupBy}';
      final reusePrev = silent &&
          !forceNetwork &&
          prevWin != null &&
          _lastPrevScope == prevScope &&
          _prevLoadedAt != null &&
          n.difference(_prevLoadedAt!) <= auxWindow &&
          state.previousSummary != null &&
          state.previousBreakdown != null;
      final reuseHeatmap = !forceNetwork &&
          _lastHeatmapScope == heatmapScope &&
          state.heatmap != null &&
          _heatmapLoadedAt != null &&
          n.difference(_heatmapLoadedAt!) <= auxWindow;
      final reuseRhythm = !forceNetwork &&
          _lastRhythmScope == heatmapScope &&
          state.rhythmHourly != null &&
          _rhythmLoadedAt != null &&
          n.difference(_rhythmLoadedAt!) <= auxWindow;
      final reuseAgents = !forceNetwork &&
          _lastAgentsScope == agentsScope &&
          state.availableAgents.isNotEmpty &&
          _agentsLoadedAt != null &&
          n.difference(_agentsLoadedAt!) <= auxWindow;

      final heatTo = n;
      final today = DateTime(n.year, n.month, n.day);
      final thisWeekMonday =
          today.subtract(Duration(days: today.weekday - 1));
      final heatFrom = thisWeekMonday.subtract(const Duration(days: 23 * 7));
      final rhythmFrom = today.subtract(const Duration(days: 13));

      Future<UsageBreakdown?> safeBreakdown(
        String group, {
        DateTime? f,
        DateTime? t,
        String? agentOverride,
      }) {
        final rf = f ?? from;
        final rt = t ?? to;
        return client
            .fetchUsageBreakdown(
              from: rf,
              to: rt,
              groupBy: group,
              machineId: q.machineId,
              agent: agentOverride,
            )
            .catchError((_) => UsageBreakdown(
                  from: rf,
                  to: rt,
                  groupBy: group,
                  groups: const [],
                ));
      }

      final results = await Future.wait<Object?>([
        // 0: summary
        client.fetchUsageSummary(
          from: from,
          to: to,
          machineId: q.machineId,
          agent: q.agent,
        ),
        // 1: current groupBy breakdown
        client.fetchUsageBreakdown(
          from: from,
          to: to,
          groupBy: q.groupBy,
          machineId: q.machineId,
          agent: q.agent,
        ),
        // 2: trend
        client.fetchUsageBreakdown(
          from: trendFrom,
          to: trendTo,
          groupBy: q.trendGroupBy,
          machineId: q.machineId,
          agent: q.agent,
        ),
        // 3: heatmap（非核心统计，异常时保留上次结果，避免拖垮主指标更新）
        reuseHeatmap
            ? Future<Object?>.value(state.heatmap)
            : client
                .fetchUsageBreakdown(
                  from: heatFrom,
                  to: heatTo,
                  groupBy: 'day',
                  machineId: q.machineId,
                  agent: q.agent,
                )
                .then<Object?>((v) => v)
                .catchError((_) => state.heatmap),
        // 4: agentTrend
        safeBreakdown(
          q.agentTrendGroupBy,
          f: trendFrom,
          t: trendTo,
          agentOverride: q.agent,
        ),
        // 5: availableAgents (unfiltered by agent)
        reuseAgents
            ? Future<Object?>.value(null)
            : safeBreakdown('agent', f: heatFrom, t: heatTo),
        // 6: previousSummary
        prevWin == null
            ? Future<Object?>.value(null)
            : (reusePrev
                ? Future<Object?>.value(state.previousSummary)
                : client
                    .fetchUsageSummary(
                      from: prevWin.$1,
                      to: prevWin.$2,
                      machineId: q.machineId,
                      agent: q.agent,
                    )
                    .then<Object?>((v) => v)
                    .catchError((_) => null)),
        // 7: previousBreakdown
        prevWin == null
            ? Future<Object?>.value(null)
            : (reusePrev
                ? Future<Object?>.value(state.previousBreakdown)
                : safeBreakdown(
                    q.groupBy,
                    f: prevWin.$1,
                    t: prevWin.$2,
                    agentOverride: q.agent,
                  )),
        // 8: modelBreakdown
        q.groupBy == 'model'
            ? Future<Object?>.value(null)
            : safeBreakdown('model', agentOverride: q.agent),
        // 9: agentBreakdown
        q.groupBy == 'agent'
            ? Future<Object?>.value(null)
            : safeBreakdown('agent', agentOverride: q.agent),
        // 10: projectBreakdown
        q.groupBy == 'project'
            ? Future<Object?>.value(null)
            : safeBreakdown('project', agentOverride: q.agent),
        // 11: machineBreakdown
        q.groupBy == 'machine'
            ? Future<Object?>.value(null)
            : safeBreakdown('machine', agentOverride: q.agent),
        // 12: rhythmHourly (14-day hourly rollup for 7×24 matrix)
        reuseRhythm
            ? Future<Object?>.value(state.rhythmHourly)
            : safeBreakdown(
                'hour',
                f: rhythmFrom,
                t: heatTo,
                agentOverride: q.agent,
              ),
      ]);
      if (seq != _reqSeq || !mounted) return;
      final summary = results[0]! as UsageSummary;
      final breakdown = results[1]! as UsageBreakdown;
      final trend = results[2]! as UsageBreakdown;
      final heatmap = results[3] as UsageBreakdown?;
      final agentTrend = results[4] as UsageBreakdown?;
      final agentListBd = results[5] as UsageBreakdown?;
      final previousSummary = results[6] as UsageSummary?;
      final previousBreakdown = results[7] as UsageBreakdown?;
      final modelBreakdown =
          q.groupBy == 'model' ? breakdown : (results[8] as UsageBreakdown?);
      final agentBreakdown =
          q.groupBy == 'agent' ? breakdown : (results[9] as UsageBreakdown?);
      final projectBreakdown =
          q.groupBy == 'project' ? breakdown : (results[10] as UsageBreakdown?);
      final machineBreakdown =
          q.groupBy == 'machine' ? breakdown : (results[11] as UsageBreakdown?);
      final rhythmHourly = results[12] as UsageBreakdown?;

      final reportedAgents = <String>[
        for (final g in agentListBd?.groups ?? const <UsageBreakdownGroup>[])
          if (g.key.trim().isNotEmpty) g.key.trim().toLowerCase(),
      ];
      final availableAgents = reportedAgents.isNotEmpty
          ? reportedAgents
          : state.availableAgents;
      final nowDone = DateTime.now();
      _lastRangeScope = rangeScope;
      _rangeLoadedAt = nowDone;
      _setPendingUpdates(false);
      if (!reusePrev && prevWin != null) {
        _lastPrevScope = prevScope;
        _prevLoadedAt = nowDone;
      }
      if (!reuseHeatmap && heatmap != null) {
        _lastHeatmapScope = heatmapScope;
        _heatmapLoadedAt = nowDone;
      }
      if (!reuseRhythm && rhythmHourly != null) {
        _lastRhythmScope = heatmapScope;
        _rhythmLoadedAt = nowDone;
      }
      if (!reuseAgents && availableAgents.isNotEmpty) {
        _lastAgentsScope = agentsScope;
        _agentsLoadedAt = nowDone;
      }
      final invalidateStacks =
          _stackTrendsScope != rangeScope || forceNetwork;
      final nextState = state.copyWith(
        loading: false,
        fromCache: false,
        summary: summary,
        previousSummary: previousSummary,
        clearPreviousSummary: previousSummary == null,
        breakdown: breakdown,
        previousBreakdown: previousBreakdown,
        clearPreviousBreakdown: previousBreakdown == null,
        modelBreakdown: modelBreakdown,
        agentBreakdown: agentBreakdown,
        projectBreakdown: projectBreakdown,
        machineBreakdown: machineBreakdown,
        trend: trend,
        agentTrend: agentTrend,
        clearStackTrends: invalidateStacks,
        clearLoadingStackDimension: invalidateStacks,
        heatmap: heatmap,
        rhythmHourly: rhythmHourly,
        availableAgents: availableAgents,
        clearError: true,
      );
      if (invalidateStacks) {
        _stackTrendsScope = rangeScope;
      }
      final cachedPayload = CachedUsage(
        savedAt: nowDone,
        summary: summary,
        previousSummary: previousSummary,
        breakdown: breakdown,
        previousBreakdown: previousBreakdown,
        modelBreakdown: modelBreakdown,
        agentBreakdown: agentBreakdown,
        projectBreakdown: projectBreakdown,
        machineBreakdown: machineBreakdown,
        trend: trend,
        agentTrend: agentTrend,
        heatmap: heatmap,
        rhythmHourly: rhythmHourly,
        availableAgents: availableAgents,
      );
      if (silent) {
        // 静默刷新数据无实质变化时跳过写入与落盘，彻底避免无效重建。
        if (_sameUsageSnapshotData(state, nextState)) {
          return;
        }
        UiInteractionGate.instance.runWhenIdle('usage_silent', () {
          if (!mounted || seq != _reqSeq) return;
          state = nextState;
          if (_activeNonAgentStackDim != null) {
            unawaited(loadStackTrend(_activeNonAgentStackDim!, force: true));
          }
        });
        _scheduleCacheWrite(cacheKey, cachedPayload);
      } else {
        _cancelPendingCacheWrite();
        state = nextState;
        if (_activeNonAgentStackDim != null &&
            (invalidateStacks ||
                !state.stackTrends.containsKey(_activeNonAgentStackDim!))) {
          unawaited(loadStackTrend(_activeNonAgentStackDim!, force: true));
        }
        await _cache.write(cacheKey, cachedPayload);
      }
    } catch (e) {
      if (seq != _reqSeq || !mounted) return;
      if (silent) return;
      state = state.copyWith(
        loading: false,
        error: state.summary == null ? e.toString() : null,
      );
    } finally {
      if (acquiredSilentGate) {
        _liveGate.markCompleted(
          onPending: () {
            if (!mounted || !_pageVisible) return;
            unawaited(refresh(silent: true));
          },
        );
      } else if (!silent && seq == _reqSeq) {
        _inFlightNonSilent = false;
        _liveGate.markExternalRefreshCompleted();
        if (_dirtyWhileHidden && _pageVisible && mounted) {
          _dirtyWhileHidden = false;
          _liveGate.schedule(() {
            if (!mounted || !_pageVisible) return;
            unawaited(refresh(silent: true));
          });
        }
      }
    }
  }
}

/// 首页总览专用的今日汇总、昨日同期基线、按小时趋势、渠道与设备分布、以及各设备近 12 小时活跃度。
class TodayOverviewUsage {
  const TodayOverviewUsage({
    required this.summary,
    this.yesterdaySummary,
    required this.hourlyTrend,
    required this.hourlyByAgent,
    this.byAgent,
    this.byMachine,
    this.machineHourly12 = const {},
    this.topSessions = const [],
  });

  final UsageSummary summary;
  final UsageSummary? yesterdaySummary;
  final UsageBreakdown hourlyTrend;
  final UsageBreakdown hourlyByAgent;
  final UsageBreakdown? byAgent;
  final UsageBreakdown? byMachine;

  /// machineId -> 近 12 小时每小时用量（共 12 桶，从旧到新），用于设备活跃状态条带。
  final Map<String, List<int>> machineHourly12;
  final List<SessionHistoryItem> topSessions;
}

class TodayOverviewRepository
    extends StateNotifier<AsyncValue<TodayOverviewUsage?>> {
  TodayOverviewRepository(
    this._ref, {
    RestClient Function(String baseUrl, String apiKey)? clientFactory,
    Duration liveDebounce = const Duration(milliseconds: 1500),
    Duration? liveMinInterval,
    Duration fallbackPollInterval = const Duration(seconds: 60),
  })  : _clientFactory = clientFactory ?? _defaultRestClient,
        _liveGate = LiveRefreshGate(
          debounce: liveDebounce,
          minInterval: liveMinInterval ??
              (liveDebounce < const Duration(milliseconds: 250)
                  ? liveDebounce
                  : const Duration(seconds: 6)),
        ),
        super(const AsyncValue.loading()) {
    _ref.listen<ActiveConnection>(activeConnectionProvider, (prev, next) {
      if (prev?.endpointKey != next.endpointKey) {
        _reqSeq++;
        _inFlightNonSilent = false;
        _liveGate.cancelPending();
        _auxLoadedAt = null;
        _auxMachineSig = null;
        _setPendingUpdates(false);
        UiInteractionGate.instance.cancelPending('overview_silent');
        state = (next.demoMode || next.canRequestApi || next.isStarting)
            ? const AsyncValue.loading()
            : const AsyncValue.data(null);
        unawaited(refresh());
      }
    });
    // 仅在设备集合真实变化或设备删除时重载，避免轮询创建新列表引用触发高频请求风暴。
    _ref.listen<String>(
      statusRepositoryProvider.select((s) => s.machineIdsSignature),
      (prev, next) {
        if (prev != next) {
          _auxMachineSig = null;
          if (_pageVisible || state.valueOrNull == null) {
            unawaited(refresh(silent: state.valueOrNull != null));
          } else {
            _dirtyWhileHidden = true;
          }
        }
      },
    );
    _ref.listen<int>(
      statusRepositoryProvider.select((s) => s.machineDeletedSeq),
      (prev, next) {
        if (next != prev && next > 0) {
          _auxLoadedAt = null;
          _auxMachineSig = null;
          unawaited(refresh(silent: state.valueOrNull != null));
        }
      },
    );
    _ref.listen<UsageUpdateSignal>(
      usageUpdateSignalProvider,
      (prev, next) {
        if (next.seq != prev?.seq && next.seq > 0) {
          onUsageUpdated();
        }
      },
    );
  }

  static RestClient _defaultRestClient(String baseUrl, String apiKey) =>
      RestClient(baseUrl: baseUrl, apiKey: apiKey);

  final Ref _ref;
  final RestClient Function(String baseUrl, String apiKey) _clientFactory;
  final LiveRefreshGate _liveGate;

  static const _auxReuseWindow = Duration(seconds: 60);

  int _reqSeq = 0;
  bool _inFlightNonSilent = false;
  bool _pageVisible = false;
  bool _dirtyWhileHidden = false;
  PageAutoRefreshInterval _autoRefreshInterval = PageAutoRefreshInterval.off;
  DateTime? _auxLoadedAt;
  String? _auxMachineSig;
  Timer? _pollTimer;

  ActiveConnection get _conn => _ref.read(activeConnectionProvider);
  PageAutoRefreshInterval get autoRefreshInterval => _autoRefreshInterval;

  void _setPendingUpdates(bool value) {
    if (!mounted) return;
    try {
      final ctrl = _ref.read(overviewHasPendingUpdatesProvider.notifier);
      if (ctrl.state != value) {
        ctrl.state = value;
      }
    } catch (_) {}
  }

  void _syncAutoRefreshProvider(PageAutoRefreshInterval value) {
    if (!mounted) return;
    try {
      final ctrl = _ref.read(overviewAutoRefreshProvider.notifier);
      if (ctrl.state != value) {
        ctrl.state = value;
      }
    } catch (_) {}
  }

  /// 开启或关闭总览页定时自动刷新；仅在页面可见时有效，离开页面自动关闭。
  void setAutoRefresh(
    PageAutoRefreshInterval interval, {
    Duration? intervalOverrideForTest,
  }) {
    _autoRefreshInterval = interval;
    _syncAutoRefreshProvider(interval);
    _pollTimer?.cancel();
    _pollTimer = null;
    final period = intervalOverrideForTest ?? interval.duration;
    if (!_pageVisible || !interval.isEnabled || period == null) return;
    _pollTimer = Timer.periodic(period, (_) {
      if (!mounted || !_pageVisible || !_autoRefreshInterval.isEnabled) return;
      final c = _conn;
      if (!c.canRequestApi) return;
      unawaited(refresh(silent: true));
    });
  }

  @override
  void dispose() {
    _liveGate.dispose();
    _pollTimer?.cancel();
    UiInteractionGate.instance.cancelPending('overview_silent');
    super.dispose();
  }

  /// 同步总览/设备页可见状态：离开页面立即停止定时自动刷新并失效；回到页面且有新数据时按需补刷一次。
  void setPageVisible(bool visible) {
    if (_pageVisible == visible) return;
    _pageVisible = visible;
    if (!visible) {
      _liveGate.cancelPending();
      _pollTimer?.cancel();
      _pollTimer = null;
      if (_autoRefreshInterval != PageAutoRefreshInterval.off) {
        _autoRefreshInterval = PageAutoRefreshInterval.off;
        _syncAutoRefreshProvider(PageAutoRefreshInterval.off);
      }
      return;
    }
    final c = _conn;
    if (!c.canRequestApi) return;
    final hasPending = _ref.read(overviewHasPendingUpdatesProvider);
    final needLoad = state.valueOrNull == null || _dirtyWhileHidden || hasPending;
    if (!_inFlightNonSilent && !_liveGate.isInFlight && needLoad) {
      _dirtyWhileHidden = false;
      unawaited(refresh(silent: state.valueOrNull != null));
    }
  }

  /// 应用回前台时：若已开启定时自动刷新或期间收到新用量，则静默补刷一次。
  void onAppResumed() {
    final c = _conn;
    if (!c.canRequestApi) return;
    if (!_pageVisible) {
      _dirtyWhileHidden = true;
      return;
    }
    if (_autoRefreshInterval.isEnabled ||
        _dirtyWhileHidden ||
        _ref.read(overviewHasPendingUpdatesProvider)) {
      _dirtyWhileHidden = false;
      unawaited(refresh(silent: true));
    }
  }

  /// 收到 WebSocket usage_updated 广播后不自动触发整页重拉，仅在当前可见时亮起刷新提示点。
  void onUsageUpdated() {
    final c = _conn;
    if (!c.canRequestApi) return;
    if (!_pageVisible) {
      _dirtyWhileHidden = true;
      return;
    }
    _setPendingUpdates(true);
  }

  Future<void> refresh({bool silent = false}) async {
    final c = _conn;
    if (!c.demoMode && !c.canRequestApi) {
      _reqSeq++;
      _inFlightNonSilent = false;
      state = (c.isLocalMode && c.isStarting)
          ? const AsyncValue.loading()
          : const AsyncValue.data(null);
      return;
    }
    if (silent && _inFlightNonSilent) {
      _dirtyWhileHidden = true;
      return;
    }
    var acquiredSilentGate = false;
    if (silent) {
      if (!_liveGate.tryBegin()) {
        return;
      }
      acquiredSilentGate = true;
    } else {
      _liveGate.cancelPending();
      UiInteractionGate.instance.cancelPending('overview_silent');
      _inFlightNonSilent = true;
      if (state.valueOrNull == null) {
        state = const AsyncValue.loading();
      }
    }
    final seq = ++_reqSeq;
    _dirtyWhileHidden = false;
    final statusSnap = _ref.read(statusRepositoryProvider);
    final machines = statusSnap.machines;
    final machineSig = statusSnap.machineIdsSignature;
    final now = DateTime.now();
    final from = DateTime(now.year, now.month, now.day);
    final prevFrom = from.subtract(const Duration(days: 1));
    final prevTo = prevFrom.add(now.difference(from));
    final weekFrom = now.subtract(const Duration(days: 7));
    final last12End = DateTime(now.year, now.month, now.day, now.hour);
    final last12Start = last12End.subtract(const Duration(hours: 11));

    try {
      if (c.demoMode) {
        final demoTop = demoSessionHistoryPage(
          const SessionHistoryQueryState(sort: 'real_usage'),
        ).items.take(6).toList();
        if (seq != _reqSeq || !mounted) return;
        _setPendingUpdates(false);
        state = AsyncValue.data(
          TodayOverviewUsage(
            summary: _demoSummary(from, now),
            yesterdaySummary: _demoPreviousSummary(prevFrom, prevTo),
            hourlyTrend: _demoTrend(from, now, byHour: true),
            hourlyByAgent: _demoAgentTrend(from, now, byHour: true),
            byAgent: _demoBreakdown(from, now, 'agent'),
            byMachine: _demoBreakdown(from, now, 'machine'),
            machineHourly12: _demoMachineHourly12(machines),
            topSessions: demoTop,
          ),
        );
        return;
      }

      final client = _clientFactory(c.baseUrl, c.apiKey);
      final topMachines = machines.take(6).toList();
      final existing = state.valueOrNull;
      // 静默增量刷新时复用 60 秒内的昨日基线、高耗会话与逐台 12h 活跃条带，将并发请求从最多 13 条压至 5 条。
      final reuseAux = silent &&
          existing != null &&
          _auxLoadedAt != null &&
          _auxMachineSig == machineSig &&
          now.difference(_auxLoadedAt!) <= _auxReuseWindow;

      final results = await Future.wait<Object?>([
        client.fetchUsageSummary(from: from, to: now),
        client.fetchUsageBreakdown(from: from, to: now, groupBy: 'hour'),
        client
            .fetchUsageBreakdown(from: from, to: now, groupBy: 'hour_agent')
            .catchError((_) => UsageBreakdown(
                  from: from,
                  to: now,
                  groupBy: 'hour_agent',
                  groups: const [],
                )),
        client
            .fetchUsageBreakdown(from: from, to: now, groupBy: 'agent')
            .catchError((_) => UsageBreakdown(
                  from: from,
                  to: now,
                  groupBy: 'agent',
                  groups: const [],
                )),
        reuseAux
            ? Future<Object?>.value(null)
            : client
                .fetchSessionHistory(
                  from: weekFrom,
                  to: now,
                  sort: 'real_usage',
                  rollupSubagents: true,
                  limit: 6,
                  offset: 0,
                )
                .catchError((_) => const SessionHistoryPage()),
        reuseAux
            ? Future<Object?>.value(existing.yesterdaySummary)
            : client
                .fetchUsageSummary(from: prevFrom, to: prevTo)
                .then<Object?>((v) => v)
                .catchError((_) => null),
        client
            .fetchUsageBreakdown(from: from, to: now, groupBy: 'machine')
            .catchError((_) => UsageBreakdown(
                  from: from,
                  to: now,
                  groupBy: 'machine',
                  groups: const [],
                )),
        if (!reuseAux)
          for (final m in topMachines)
            client
                .fetchUsageBreakdown(
                  from: last12Start,
                  to: now,
                  groupBy: 'hour',
                  machineId: m.machineId,
                )
                .catchError((_) => UsageBreakdown(
                      from: last12Start,
                      to: now,
                      groupBy: 'hour',
                      groups: const [],
                    )),
      ]);
      if (seq != _reqSeq || !mounted) return;
      final topSessions = reuseAux
          ? existing.topSessions
          : ((results[4] as SessionHistoryPage?)?.items ?? const []);
      final hourlyMap = reuseAux
          ? existing.machineHourly12
          : <String, List<int>>{
              for (var i = 0; i < topMachines.length; i++)
                if (results[7 + i] is UsageBreakdown)
                  topMachines[i].machineId: _alignHourlyBuckets(
                    results[7 + i]! as UsageBreakdown,
                    last12Start,
                    12,
                  ),
            };
      final doneAt = DateTime.now();
      _setPendingUpdates(false);
      if (!reuseAux) {
        _auxLoadedAt = doneAt;
        _auxMachineSig = machineSig;
      }
      final nextData = TodayOverviewUsage(
        summary: results[0]! as UsageSummary,
        yesterdaySummary: results[5] as UsageSummary?,
        hourlyTrend: results[1]! as UsageBreakdown,
        hourlyByAgent: results[2]! as UsageBreakdown,
        byAgent: results[3] as UsageBreakdown?,
        byMachine: results[6] as UsageBreakdown?,
        machineHourly12: hourlyMap,
        topSessions: topSessions,
      );
      if (silent) {
        if (_sameTodayOverviewUsage(state.valueOrNull, nextData)) {
          return;
        }
        UiInteractionGate.instance.runWhenIdle('overview_silent', () {
          if (!mounted || seq != _reqSeq) return;
          state = AsyncValue.data(nextData);
        });
      } else {
        state = AsyncValue.data(nextData);
      }
    } catch (_) {
      if (seq != _reqSeq || !mounted) return;
      // 静默或已有数据时保留上次有效快照，避免网络抖动把总览卡片冲成横杠。
      if (state.valueOrNull == null) {
        state = const AsyncValue.data(null);
      }
    } finally {
      if (acquiredSilentGate) {
        _liveGate.markCompleted(
          onPending: () {
            if (!mounted || !_pageVisible) return;
            unawaited(refresh(silent: true));
          },
        );
      } else if (!silent && seq == _reqSeq) {
        _inFlightNonSilent = false;
        _liveGate.markExternalRefreshCompleted();
        if (_dirtyWhileHidden && _pageVisible && mounted) {
          _dirtyWhileHidden = false;
          _liveGate.schedule(() {
            if (!mounted || !_pageVisible) return;
            unawaited(refresh(silent: true));
          });
        }
      }
    }
  }
}

bool _sameUsageMetrics(UsageMetrics? a, UsageMetrics? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null) return false;
  return a.inputTokens == b.inputTokens &&
      a.outputTokens == b.outputTokens &&
      a.reasoningTokens == b.reasoningTokens &&
      a.cacheWriteTokens == b.cacheWriteTokens &&
      a.cacheHitTokens == b.cacheHitTokens &&
      a.realUsage == b.realUsage &&
      a.cacheHitRate == b.cacheHitRate &&
      a.estimatedCostUsd == b.estimatedCostUsd &&
      a.cacheSavedUsd == b.cacheSavedUsd &&
      a.eventCount == b.eventCount &&
      a.priced == b.priced &&
      a.avgTtftMs == b.avgTtftMs &&
      a.p50TtftMs == b.p50TtftMs &&
      a.p90TtftMs == b.p90TtftMs &&
      a.ttftCount == b.ttftCount &&
      a.avgTps == b.avgTps &&
      a.peakTps == b.peakTps &&
      a.tpsMode == b.tpsMode &&
      a.tpsCount == b.tpsCount &&
      a.totalDurationMs == b.totalDurationMs;
}

bool _sameUsageSummary(UsageSummary? a, UsageSummary? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null) return false;
  return _sameUsageMetrics(a.metrics, b.metrics);
}

bool _sameUsageBreakdown(UsageBreakdown? a, UsageBreakdown? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null) return false;
  if (a.groupBy != b.groupBy || a.groups.length != b.groups.length) {
    return false;
  }
  for (var i = 0; i < a.groups.length; i++) {
    final ga = a.groups[i];
    final gb = b.groups[i];
    if (ga.key != gb.key || !_sameUsageMetrics(ga.metrics, gb.metrics)) {
      return false;
    }
  }
  return true;
}

bool _sameStringList(List<String> a, List<String> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _sameStackTrends(
  Map<UsageTrendStackDimension, UsageBreakdown> a,
  Map<UsageTrendStackDimension, UsageBreakdown> b,
) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (final e in a.entries) {
    if (!_sameUsageBreakdown(e.value, b[e.key])) return false;
  }
  return true;
}

bool _sameUsageSnapshotData(UsageSnapshot a, UsageSnapshot b) {
  return a.loading == b.loading &&
      a.fromCache == b.fromCache &&
      a.error == b.error &&
      a.loadingStackDimension == b.loadingStackDimension &&
      _sameUsageSummary(a.summary, b.summary) &&
      _sameUsageSummary(a.previousSummary, b.previousSummary) &&
      _sameUsageBreakdown(a.breakdown, b.breakdown) &&
      _sameUsageBreakdown(a.previousBreakdown, b.previousBreakdown) &&
      _sameUsageBreakdown(a.modelBreakdown, b.modelBreakdown) &&
      _sameUsageBreakdown(a.agentBreakdown, b.agentBreakdown) &&
      _sameUsageBreakdown(a.projectBreakdown, b.projectBreakdown) &&
      _sameUsageBreakdown(a.machineBreakdown, b.machineBreakdown) &&
      _sameUsageBreakdown(a.trend, b.trend) &&
      _sameUsageBreakdown(a.agentTrend, b.agentTrend) &&
      _sameStackTrends(a.stackTrends, b.stackTrends) &&
      _sameUsageBreakdown(a.heatmap, b.heatmap) &&
      _sameUsageBreakdown(a.rhythmHourly, b.rhythmHourly) &&
      _sameStringList(a.availableAgents, b.availableAgents);
}

bool _sameTodayOverviewUsage(TodayOverviewUsage? a, TodayOverviewUsage? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null) return false;
  if (!_sameUsageSummary(a.summary, b.summary) ||
      !_sameUsageSummary(a.yesterdaySummary, b.yesterdaySummary) ||
      !_sameUsageBreakdown(a.hourlyTrend, b.hourlyTrend) ||
      !_sameUsageBreakdown(a.hourlyByAgent, b.hourlyByAgent) ||
      !_sameUsageBreakdown(a.byAgent, b.byAgent) ||
      !_sameUsageBreakdown(a.byMachine, b.byMachine)) {
    return false;
  }
  if (a.machineHourly12.length != b.machineHourly12.length) return false;
  for (final entry in a.machineHourly12.entries) {
    final other = b.machineHourly12[entry.key];
    if (other == null || other.length != entry.value.length) return false;
    for (var i = 0; i < entry.value.length; i++) {
      if (entry.value[i] != other[i]) return false;
    }
  }
  if (a.topSessions.length != b.topSessions.length) return false;
  for (var i = 0; i < a.topSessions.length; i++) {
    final sa = a.topSessions[i];
    final sb = b.topSessions[i];
    if (sa.machineId != sb.machineId ||
        sa.agent != sb.agent ||
        sa.sessionId != sb.sessionId ||
        sa.title != sb.title ||
        sa.turnCount != sb.turnCount ||
        sa.durationSec != sb.durationSec ||
        !_sameUsageMetrics(sa.metrics, sb.metrics)) {
      return false;
    }
  }
  return true;
}

final todayOverviewUsageProvider = StateNotifierProvider<
    TodayOverviewRepository, AsyncValue<TodayOverviewUsage?>>((ref) {
  final repo = TodayOverviewRepository(ref);
  Future.microtask(repo.refresh);
  return repo;
});

List<int> _alignHourlyBuckets(
  UsageBreakdown bd,
  DateTime startHour,
  int count,
) {
  final byKey = <String, int>{};
  for (final g in bd.groups) {
    final norm = g.key.trim().replaceFirst(' ', 'T');
    final prefix = norm.length >= 13 ? norm.substring(0, 13) : norm;
    byKey[prefix] = (byKey[prefix] ?? 0) + g.metrics.realUsage;
  }
  final out = <int>[];
  for (var i = 0; i < count; i++) {
    final h = startHour.add(Duration(hours: i));
    final key =
        '${h.year.toString().padLeft(4, '0')}-${h.month.toString().padLeft(2, '0')}-${h.day.toString().padLeft(2, '0')}T${h.hour.toString().padLeft(2, '0')}';
    out.add(byKey[key] ?? 0);
  }
  return out;
}

Map<String, List<int>> _demoMachineHourly12(List<Machine> machines) {
  final presets = <List<int>>[
    [0, 320000, 1450000, 2100000, 890000, 0, 1650000, 3200000, 2850000, 1900000, 2400000, 3100000],
    [0, 0, 620000, 1280000, 1940000, 2600000, 1400000, 750000, 1800000, 2100000, 950000, 1420000],
    [180000, 420000, 0, 0, 520000, 880000, 640000, 0, 480000, 920000, 760000, 540000],
    [0, 0, 0, 320000, 480000, 0, 0, 0, 260000, 0, 0, 0],
  ];
  final out = <String, List<int>>{};
  for (var i = 0; i < machines.length; i++) {
    out[machines[i].machineId] = presets[i % presets.length];
  }
  return out;
}

UsageSummary _demoPreviousSummary(DateTime from, DateTime to) {
  return UsageSummary(
    from: from,
    to: to,
    metrics: const UsageMetrics(
      inputTokens: 1580000,
      outputTokens: 196000,
      reasoningTokens: 29000,
      cacheWriteTokens: 370000,
      cacheHitTokens: 36800000,
      realUsage: 38975000,
      cacheHitRate: 0.938,
      estimatedCostUsd: 10.82,
      eventCount: 314,
      priced: true,
    ),
  );
}

UsageBreakdown _demoPreviousBreakdown(
  DateTime from,
  DateTime to,
  String groupBy,
) {
  final curr = _demoBreakdown(from, to, groupBy);
  const factors = [0.76, 1.18, 0.62, 1.32, 0.85];
  final prevGroups = <UsageBreakdownGroup>[];
  for (var i = 0; i < curr.groups.length; i++) {
    final g = curr.groups[i];
    final f = factors[i % factors.length];
    final m = g.metrics;
    prevGroups.add(
      UsageBreakdownGroup(
        key: g.key,
        sessionMeta: g.sessionMeta,
        metrics: UsageMetrics(
          inputTokens: (m.inputTokens * f).round(),
          outputTokens: (m.outputTokens * f).round(),
          reasoningTokens: (m.reasoningTokens * f).round(),
          cacheWriteTokens: (m.cacheWriteTokens * f).round(),
          cacheHitTokens: (m.cacheHitTokens * f).round(),
          realUsage: (m.realUsage * f).round(),
          cacheHitRate: m.cacheHitRate,
          estimatedCostUsd:
              m.estimatedCostUsd == null ? null : m.estimatedCostUsd! * f,
          eventCount: (m.eventCount * f).round().clamp(1, 99999),
          priced: m.priced,
        ),
      ),
    );
  }
  return UsageBreakdown(
    from: from,
    to: to,
    groupBy: groupBy,
    groups: prevGroups,
  );
}

UsageBreakdown _demoRhythmHourly() {
  final now = DateTime.now();
  final endDay = DateTime(now.year, now.month, now.day);
  final startDay = endDay.subtract(const Duration(days: 13));
  final groups = <UsageBreakdownGroup>[];
  var cursor = startDay;
  while (!cursor.isAfter(endDay)) {
    final weekend = cursor.weekday == DateTime.saturday ||
        cursor.weekday == DateTime.sunday;
    for (var h = 0; h < 24; h++) {
      double weight = 0.0;
      if (h >= 9 && h <= 12) {
        weight = weekend ? 0.25 : 0.72;
      } else if (h >= 14 && h <= 18) {
        weight = weekend ? 0.35 : 0.92;
      } else if (h >= 20 && h <= 23) {
        weight = weekend ? 0.68 : 0.86;
      } else if (h == 0 || h == 1) {
        weight = weekend ? 0.3 : 0.18;
      }
      if (weight <= 0) continue;
      final jitter = 0.7 + (((cursor.day * 17 + h * 13) % 7) * 0.09);
      final usage = (1200000 * weight * jitter).round();
      final key =
          '${cursor.year.toString().padLeft(4, '0')}-${cursor.month.toString().padLeft(2, '0')}-${cursor.day.toString().padLeft(2, '0')}T${h.toString().padLeft(2, '0')}';
      groups.add(
        UsageBreakdownGroup(
          key: key,
          metrics: UsageMetrics(
            realUsage: usage,
            eventCount: (usage / 85000).round().clamp(1, 40),
            estimatedCostUsd: usage / 1e6 * 0.31,
            priced: true,
          ),
        ),
      );
    }
    cursor = cursor.add(const Duration(days: 1));
  }
  return UsageBreakdown(
    from: startDay,
    to: now,
    groupBy: 'hour',
    groups: groups,
  );
}

UsageSummary _demoSummary(DateTime from, DateTime to) {
  return UsageSummary(
    from: from,
    to: to,
    metrics: const UsageMetrics(
      inputTokens: 1821322,
      outputTokens: 223823,
      reasoningTokens: 38400,
      cacheWriteTokens: 412000,
      cacheHitTokens: 43426048,
      realUsage: 45883193,
      cacheHitRate: 0.951,
      estimatedCostUsd: 12.34,
      eventCount: 368,
      priced: true,
    ),
  );
}

UsageBreakdown _demoBreakdown(DateTime from, DateTime to, String groupBy) {
  final List<UsageBreakdownGroup> groups;
  switch (groupBy) {
    case 'session':
      groups = const [
        UsageBreakdownGroup(
          key: 'ThinkPad-X1\x1fclaude\x1fsess-demo-1\x1f多代理令牌统计对齐',
          metrics: UsageMetrics(
            inputTokens: 620000,
            outputTokens: 82000,
            cacheWriteTokens: 160000,
            cacheHitTokens: 19800000,
            realUsage: 20662000,
            eventCount: 96,
            estimatedCostUsd: 5.18,
            priced: true,
            cacheHitRate: 0.962,
          ),
          sessionMeta: UsageSessionMeta(
            machineId: 'thinkpad',
            machineName: 'ThinkPad-X1',
            agent: 'claude',
            sessionId: 'sess-demo-1',
            title: '多代理令牌统计对齐',
            cwd: '/home/u/projects/agent-status',
            durationSec: 2340,
            turnCount: 18,
            subagentCount: 2,
          ),
        ),
        UsageBreakdownGroup(
          key: 'MacBook-Pro\x1fcodex\x1fsess-demo-2\x1f重构同步管线',
          metrics: UsageMetrics(
            inputTokens: 480000,
            outputTokens: 64000,
            reasoningTokens: 21000,
            cacheWriteTokens: 98000,
            cacheHitTokens: 11200000,
            realUsage: 11842000,
            eventCount: 68,
            estimatedCostUsd: 3.42,
            priced: true,
            cacheHitRate: 0.951,
          ),
          sessionMeta: UsageSessionMeta(
            machineId: 'macbook',
            machineName: 'MacBook-Pro',
            agent: 'codex',
            sessionId: 'sess-demo-2',
            title: '重构同步管线',
            cwd: '/Users/u/work/file-center',
            durationSec: 1620,
            turnCount: 12,
            subagentCount: 1,
          ),
        ),
        UsageBreakdownGroup(
          key: 'ThinkPad-X1\x1fopencode\x1fsess-demo-3\x1f修复定价表解析',
          metrics: UsageMetrics(
            inputTokens: 210000,
            outputTokens: 28000,
            cacheWriteTokens: 54000,
            cacheHitTokens: 4600000,
            realUsage: 4892000,
            eventCount: 34,
            estimatedCostUsd: 1.12,
            priced: true,
            cacheHitRate: 0.945,
          ),
          sessionMeta: UsageSessionMeta(
            machineId: 'thinkpad',
            machineName: 'ThinkPad-X1',
            agent: 'opencode',
            sessionId: 'sess-demo-3',
            title: '修复定价表解析',
            cwd: '/home/u/projects/agent-status',
            durationSec: 780,
            turnCount: 7,
          ),
        ),
      ];
    case 'project':
      groups = const [
        UsageBreakdownGroup(
          key: 'ThinkPad-X1\x1f/home/u/projects/agent-status',
          metrics: UsageMetrics(
            inputTokens: 800000,
            outputTokens: 100000,
            cacheWriteTokens: 180000,
            cacheHitTokens: 24200000,
            realUsage: 25280000,
            eventCount: 182,
            estimatedCostUsd: 6.45,
            priced: true,
            cacheHitRate: 0.961,
          ),
        ),
        UsageBreakdownGroup(
          key: 'MacBook-Pro\x1f/Users/u/work/file-center',
          metrics: UsageMetrics(
            inputTokens: 640000,
            outputTokens: 86000,
            reasoningTokens: 24000,
            cacheWriteTokens: 140000,
            cacheHitTokens: 13400000,
            realUsage: 14266000,
            eventCount: 124,
            estimatedCostUsd: 4.14,
            priced: true,
            cacheHitRate: 0.945,
          ),
        ),
        UsageBreakdownGroup(
          key: 'Mac mini\x1f/Users/u/docs/guide',
          metrics: UsageMetrics(
            inputTokens: 240000,
            outputTokens: 26000,
            cacheWriteTokens: 62000,
            cacheHitTokens: 4200000,
            realUsage: 4528000,
            eventCount: 44,
            estimatedCostUsd: 1.28,
            priced: true,
            cacheHitRate: 0.933,
          ),
        ),
        UsageBreakdownGroup(
          key: 'Ubuntu-Server\x1f/opt/apps/analytics',
          metrics: UsageMetrics(
            inputTokens: 141322,
            outputTokens: 11823,
            cacheWriteTokens: 30000,
            cacheHitTokens: 1626048,
            realUsage: 1809193,
            eventCount: 18,
            estimatedCostUsd: 0.47,
            priced: true,
            cacheHitRate: 0.905,
          ),
        ),
      ];
    case 'machine':
      groups = const [
        UsageBreakdownGroup(
          key: 'ThinkPad-X1',
          metrics: UsageMetrics(
            inputTokens: 820000,
            outputTokens: 96000,
            cacheWriteTokens: 190000,
            cacheHitTokens: 18500000,
            realUsage: 19606000,
            eventCount: 142,
            estimatedCostUsd: 5.42,
            priced: true,
            cacheHitRate: 0.948,
          ),
        ),
        UsageBreakdownGroup(
          key: 'MacBook-Pro',
          metrics: UsageMetrics(
            inputTokens: 640000,
            outputTokens: 88000,
            reasoningTokens: 24000,
            cacheWriteTokens: 140000,
            cacheHitTokens: 15200000,
            realUsage: 16068000,
            eventCount: 118,
            estimatedCostUsd: 4.18,
            priced: true,
            cacheHitRate: 0.951,
          ),
        ),
        UsageBreakdownGroup(
          key: 'Mac mini',
          metrics: UsageMetrics(
            inputTokens: 210000,
            outputTokens: 31000,
            cacheWriteTokens: 52000,
            cacheHitTokens: 6400000,
            realUsage: 6693000,
            eventCount: 64,
            estimatedCostUsd: 1.85,
            priced: true,
            cacheHitRate: 0.961,
          ),
        ),
        UsageBreakdownGroup(
          key: 'Ubuntu-Server',
          metrics: UsageMetrics(
            inputTokens: 151322,
            outputTokens: 8823,
            cacheWriteTokens: 30000,
            cacheHitTokens: 3326048,
            realUsage: 3516193,
            eventCount: 44,
            estimatedCostUsd: 0.89,
            priced: true,
            cacheHitRate: 0.948,
          ),
        ),
      ];
    case 'agent':
      groups = const [
        UsageBreakdownGroup(
          key: 'claude',
          metrics: UsageMetrics(
            inputTokens: 920000,
            outputTokens: 112000,
            cacheWriteTokens: 240000,
            cacheHitTokens: 26800000,
            realUsage: 28072000,
            eventCount: 196,
            estimatedCostUsd: 7.42,
            priced: true,
            cacheHitRate: 0.958,
          ),
        ),
        UsageBreakdownGroup(
          key: 'codex',
          metrics: UsageMetrics(
            inputTokens: 681322,
            outputTokens: 85823,
            reasoningTokens: 38400,
            cacheWriteTokens: 132000,
            cacheHitTokens: 13126048,
            realUsage: 14025193,
            eventCount: 128,
            estimatedCostUsd: 4.08,
            priced: true,
            cacheHitRate: 0.941,
          ),
        ),
        UsageBreakdownGroup(
          key: 'pi',
          metrics: UsageMetrics(
            inputTokens: 220000,
            outputTokens: 26000,
            cacheWriteTokens: 40000,
            cacheHitTokens: 3500000,
            realUsage: 3786000,
            eventCount: 44,
            estimatedCostUsd: 0.84,
            priced: true,
            cacheHitRate: 0.931,
          ),
        ),
      ];
    default:
      groups = const [
        UsageBreakdownGroup(
          key: 'claude-sonnet-4-5',
          metrics: UsageMetrics(
            inputTokens: 780000,
            outputTokens: 96000,
            cacheWriteTokens: 210000,
            cacheHitTokens: 23400000,
            realUsage: 24486000,
            eventCount: 172,
            estimatedCostUsd: 6.38,
            priced: true,
            cacheHitRate: 0.959,
          ),
        ),
        UsageBreakdownGroup(
          key: 'gpt-5.2',
          metrics: UsageMetrics(
            inputTokens: 681322,
            outputTokens: 85823,
            reasoningTokens: 38400,
            cacheWriteTokens: 132000,
            cacheHitTokens: 13126048,
            realUsage: 14025193,
            eventCount: 128,
            estimatedCostUsd: 4.08,
            priced: true,
            cacheHitRate: 0.941,
          ),
        ),
        UsageBreakdownGroup(
          key: 'claude-opus-4-1',
          metrics: UsageMetrics(
            inputTokens: 140000,
            outputTokens: 16000,
            cacheWriteTokens: 30000,
            cacheHitTokens: 3400000,
            realUsage: 3586000,
            eventCount: 24,
            estimatedCostUsd: 1.04,
            priced: true,
            cacheHitRate: 0.952,
          ),
        ),
        UsageBreakdownGroup(
          key: 'deepseek-v4',
          metrics: UsageMetrics(
            inputTokens: 220000,
            outputTokens: 26000,
            cacheWriteTokens: 40000,
            cacheHitTokens: 3500000,
            realUsage: 3786000,
            eventCount: 44,
            estimatedCostUsd: 0.84,
            priced: true,
            cacheHitRate: 0.931,
          ),
        ),
      ];
  }
  return UsageBreakdown(
    from: from,
    to: to,
    groupBy: groupBy,
    groups: groups,
  );
}

UsageBreakdown _demoTrend(DateTime from, DateTime to, {required bool byHour}) {
  final groups = <UsageBreakdownGroup>[];
  if (byHour) {
    final start = DateTime(from.year, from.month, from.day, from.hour);
    for (var i = 0; i < 24; i++) {
      final d = start.add(Duration(hours: i));
      if (d.isAfter(to)) break;
      final key =
          '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}T${d.hour.toString().padLeft(2, '0')}';
      final wave = (d.hour >= 9 && d.hour <= 22) ? 1.0 : 0.25;
      final real = ((220000 + ((i * 73) % 11) * 145000) * wave).round();
      final inp = (real * 0.05).round();
      final out = (real * 0.012).round();
      final cache = real - inp - out;
      groups.add(
        UsageBreakdownGroup(
          key: key,
          metrics: UsageMetrics(
            inputTokens: inp,
            outputTokens: out,
            cacheHitTokens: cache,
            realUsage: real,
            cacheHitRate: cache / (cache + inp),
            estimatedCostUsd: real / 1e6 * 0.32,
            eventCount: (real / 42000).round().clamp(1, 45),
            priced: true,
          ),
        ),
      );
    }
    return UsageBreakdown(from: from, to: to, groupBy: 'hour', groups: groups);
  }
  final startDay = DateTime(from.year, from.month, from.day);
  final endDay = DateTime(to.year, to.month, to.day);
  final days = (endDay.difference(startDay).inDays + 1).clamp(1, 30);
  for (var i = 0; i < days; i++) {
    final d = endDay.subtract(Duration(days: days - 1 - i));
    final key =
        '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    final real = 2400000 + ((i * 37 + d.day * 13) % 10) * 850000;
    final inp = (real * 0.045).round();
    final out = (real * 0.011).round();
    final cache = real - inp - out;
    groups.add(
      UsageBreakdownGroup(
        key: key,
        metrics: UsageMetrics(
          inputTokens: inp,
          outputTokens: out,
          cacheHitTokens: cache,
          realUsage: real,
          cacheHitRate: cache / (cache + inp),
          estimatedCostUsd: real / 1e6 * 0.3,
          eventCount: 25 + (i * 7) % 60,
          priced: true,
        ),
      ),
    );
  }
  return UsageBreakdown(from: from, to: to, groupBy: 'day', groups: groups);
}

UsageBreakdown _demoAgentTrend(
  DateTime from,
  DateTime to, {
  required bool byHour,
}) {
  final base = _demoTrend(from, to, byHour: byHour);
  final out = <UsageBreakdownGroup>[];
  for (var idx = 0; idx < base.groups.length; idx++) {
    final g = base.groups[idx];
    final m = g.metrics;
    // 让不同渠道在各时段有自然的波峰错落，堆叠流图更有层次感
    final wClaude = 0.44 + ((idx * 3) % 5) * 0.04;
    final wCodex = 0.24 + ((idx * 2 + 1) % 4) * 0.04;
    final wPi = 0.14 + (idx % 3) * 0.03;
    final wOpen = 0.10 + ((idx + 2) % 3) * 0.025;
    final wSum = wClaude + wCodex + wPi + wOpen;
    final splits = [
      ('claude', wClaude / wSum),
      ('codex', wCodex / wSum),
      ('pi', wPi / wSum),
      ('opencode', wOpen / wSum),
    ];
    for (final (agent, ratio) in splits) {
      final real = (m.realUsage * ratio).round();
      final inp = (m.inputTokens * ratio).round();
      final outTok = (m.outputTokens * ratio).round();
      final cache = (m.cacheHitTokens * ratio).round();
      out.add(
        UsageBreakdownGroup(
          key: '${g.key}|$agent',
          metrics: UsageMetrics(
            inputTokens: inp,
            outputTokens: outTok,
            cacheHitTokens: cache,
            realUsage: real,
            cacheHitRate: m.cacheHitRate,
            estimatedCostUsd:
                m.estimatedCostUsd == null ? null : m.estimatedCostUsd! * ratio,
            eventCount: (m.eventCount * ratio).round().clamp(1, 999),
            priced: m.priced,
          ),
        ),
      );
    }
  }
  return UsageBreakdown(
    from: from,
    to: to,
    groupBy: byHour ? 'hour_agent' : 'day_agent',
    groups: out,
  );
}

UsageBreakdown _demoStackTrend(
  UsageTrendStackDimension dim,
  DateTime from,
  DateTime to, {
  required bool byHour,
}) {
  if (dim == UsageTrendStackDimension.agent) {
    return _demoAgentTrend(from, to, byHour: byHour);
  }
  final base = _demoTrend(from, to, byHour: byHour);
  final out = <UsageBreakdownGroup>[];
  final items = switch (dim) {
    UsageTrendStackDimension.model => const [
        ('claude-sonnet-4-5', 0.36),
        ('gpt-5.2', 0.24),
        ('deepseek-v4', 0.14),
        ('claude-opus-4-1', 0.11),
        ('gemini-2.5-pro', 0.08),
        ('qwen3-coder', 0.07),
      ],
    UsageTrendStackDimension.project => const [
        ('MacBook-Pro\x1f/work/agent-status', 0.34),
        ('MacBook-Pro\x1f/work/qingya-web', 0.22),
        ('Win-Desk\x1fD:\\proj\\docs-engine', 0.16),
        ('Linux-Box\x1f/srv/api-gateway', 0.12),
        ('MacBook-Pro\x1f/work/design-tokens', 0.09),
        ('Win-Desk\x1fD:\\proj\\cli-tools', 0.07),
      ],
    UsageTrendStackDimension.machine => const [
        ('MacBook-Pro', 0.52),
        ('Win-Desk', 0.31),
        ('Linux-Box', 0.17),
      ],
    UsageTrendStackDimension.agent => const <(String, double)>[],
  };

  for (var idx = 0; idx < base.groups.length; idx++) {
    final g = base.groups[idx];
    final m = g.metrics;
    final weights = <double>[];
    var sumW = 0.0;
    for (var j = 0; j < items.length; j++) {
      final w = items[j].$2 + (((idx * (j + 2) + j) % 5) - 2) * 0.015;
      final clamped = w < 0.02 ? 0.02 : w;
      weights.add(clamped);
      sumW += clamped;
    }
    for (var j = 0; j < items.length; j++) {
      final ratio = weights[j] / sumW;
      final real = (m.realUsage * ratio).round();
      final inp = (m.inputTokens * ratio).round();
      final outTok = (m.outputTokens * ratio).round();
      final cache = (m.cacheHitTokens * ratio).round();
      out.add(
        UsageBreakdownGroup(
          key: '${g.key}|${items[j].$1}',
          metrics: UsageMetrics(
            inputTokens: inp,
            outputTokens: outTok,
            cacheHitTokens: cache,
            realUsage: real,
            cacheHitRate: m.cacheHitRate,
            estimatedCostUsd:
                m.estimatedCostUsd == null ? null : m.estimatedCostUsd! * ratio,
            eventCount: (m.eventCount * ratio).round().clamp(1, 999),
            priced: m.priced,
          ),
        ),
      );
    }
  }
  final prefix = byHour ? 'hour' : 'day';
  return UsageBreakdown(
    from: from,
    to: to,
    groupBy: '${prefix}_${dim.name}',
    groups: out,
  );
}

UsageBreakdown _demoHeatmap() {
  final n = DateTime.now();
  final end = DateTime(n.year, n.month, n.day);
  final start = end.subtract(const Duration(days: 24 * 7 - 1));
  final groups = <UsageBreakdownGroup>[];
  var day = start;
  var i = 0;
  while (!day.isAfter(end)) {
    final key =
        '${day.year.toString().padLeft(4, '0')}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';
    final weekend =
        day.weekday == DateTime.saturday || day.weekday == DateTime.sunday;
    final usage = weekend
        ? ((i % 4 == 0) ? 450000 : 0)
        : (1200000 + ((i * 173) % 12) * 850000);
    if (usage > 0) {
      groups.add(
        UsageBreakdownGroup(
          key: key,
          metrics: UsageMetrics(
            inputTokens: (usage * 0.05).round(),
            outputTokens: (usage * 0.012).round(),
            cacheHitTokens: (usage * 0.938).round(),
            realUsage: usage,
            eventCount: (usage / 60000).round() + 2,
            priced: true,
            estimatedCostUsd: usage / 1e6 * 0.31,
          ),
        ),
      );
    }
    day = day.add(const Duration(days: 1));
    i++;
  }
  return UsageBreakdown(
    from: start,
    to: end,
    groupBy: 'day',
    groups: groups,
  );
}

final usageRepositoryProvider =
    StateNotifierProvider<UsageRepository, UsageSnapshot>((ref) {
  final repo = UsageRepository(ref);
  Future.microtask(repo.refresh);
  return repo;
});
