import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../domain/models.dart';
import '../api/rest_client.dart';
import '../prefs/active_connection.dart';
import 'live_refresh_coordinator.dart';

enum UsageEventsRange { today, day1, day7, day30, all, custom }

class UsageEventsQueryState {
  const UsageEventsQueryState({
    this.range = UsageEventsRange.day1,
    this.customFrom,
    this.customTo,
    this.customDateLabel,
    this.machineId = '',
    this.agent = '',
    this.model = '',
    this.sessionId = '',
    this.sessionLabel = '',
    this.query = '',
  });

  final UsageEventsRange range;
  final DateTime? customFrom;
  final DateTime? customTo;
  final String? customDateLabel;
  final String machineId;
  final String agent;
  final String model;
  final String sessionId;
  final String sessionLabel;
  final String query;

  bool get hasCustomDate =>
      range == UsageEventsRange.custom &&
      (customFrom != null || customTo != null);

  int get activeFilterCount {
    var count = 0;
    if (machineId.isNotEmpty) count++;
    if (agent.isNotEmpty) count++;
    if (model.isNotEmpty) count++;
    if (sessionId.isNotEmpty) count++;
    if (query.trim().isNotEmpty) count++;
    return count;
  }

  UsageEventsQueryState copyWith({
    UsageEventsRange? range,
    DateTime? customFrom,
    DateTime? customTo,
    String? customDateLabel,
    bool clearCustomDate = false,
    String? machineId,
    String? agent,
    String? model,
    String? sessionId,
    String? sessionLabel,
    bool clearSession = false,
    String? query,
  }) {
    return UsageEventsQueryState(
      range: range ?? this.range,
      customFrom: clearCustomDate ? null : (customFrom ?? this.customFrom),
      customTo: clearCustomDate ? null : (customTo ?? this.customTo),
      customDateLabel:
          clearCustomDate ? null : (customDateLabel ?? this.customDateLabel),
      machineId: machineId ?? this.machineId,
      agent: agent ?? this.agent,
      model: model ?? this.model,
      sessionId: clearSession ? '' : (sessionId ?? this.sessionId),
      sessionLabel: clearSession ? '' : (sessionLabel ?? this.sessionLabel),
      query: query ?? this.query,
    );
  }

  (DateTime?, DateTime?) window([DateTime? now]) {
    final n = now ?? DateTime.now();
    switch (range) {
      case UsageEventsRange.today:
        return (DateTime(n.year, n.month, n.day), n);
      case UsageEventsRange.day1:
        return (n.subtract(const Duration(hours: 24)), n);
      case UsageEventsRange.day7:
        return (n.subtract(const Duration(days: 7)), n);
      case UsageEventsRange.day30:
        return (n.subtract(const Duration(days: 30)), n);
      case UsageEventsRange.all:
        return (null, null);
      case UsageEventsRange.custom:
        final from = customFrom ?? DateTime(n.year, n.month, n.day);
        final to = customTo ?? n;
        return (from, to.isBefore(from) ? from : to);
    }
  }
}

class UsageEventsState {
  const UsageEventsState({
    this.query = const UsageEventsQueryState(),
    this.items = const [],
    this.total = 0,
    this.summary,
    this.nextCursor = '',
    this.hasMore = false,
    this.availableModels = const [],
    this.availableAgents = const [],
    this.loading = false,
    this.loadingMore = false,
    this.initialized = false,
    this.pendingNewCount = 0,
    this.error,
  });

  final UsageEventsQueryState query;
  final List<UsageEventItem> items;
  final int total;
  final UsageMetrics? summary;
  final String nextCursor;
  final bool hasMore;
  final List<String> availableModels;
  final List<String> availableAgents;
  final bool loading;
  final bool loadingMore;
  final bool initialized;
  /// 用户向下翻阅旧记录时新到达的实时调用条数，避免强行跳回顶部打断阅读。
  final int pendingNewCount;
  final String? error;

  UsageEventsState copyWith({
    UsageEventsQueryState? query,
    List<UsageEventItem>? items,
    int? total,
    UsageMetrics? summary,
    bool clearSummary = false,
    String? nextCursor,
    bool? hasMore,
    List<String>? availableModels,
    List<String>? availableAgents,
    bool? loading,
    bool? loadingMore,
    bool? initialized,
    int? pendingNewCount,
    String? error,
    bool clearError = false,
  }) {
    return UsageEventsState(
      query: query ?? this.query,
      items: items ?? this.items,
      total: total ?? this.total,
      summary: clearSummary ? null : (summary ?? this.summary),
      nextCursor: nextCursor ?? this.nextCursor,
      hasMore: hasMore ?? this.hasMore,
      availableModels: availableModels ?? this.availableModels,
      availableAgents: availableAgents ?? this.availableAgents,
      loading: loading ?? this.loading,
      loadingMore: loadingMore ?? this.loadingMore,
      initialized: initialized ?? this.initialized,
      pendingNewCount: pendingNewCount ?? this.pendingNewCount,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

/// 调用记录页定时自动刷新周期（默认关闭，离开页面后自动失效）。
final recordsAutoRefreshProvider = StateProvider<PageAutoRefreshInterval>(
  (ref) => PageAutoRefreshInterval.off,
);

/// 调用记录页待拉取新记录条数（独立订阅，避免新事件导致整张记录表反复重建）。
final recordsPendingNewCountProvider = StateProvider<int>((ref) => 0);

class UsageEventsRepository extends StateNotifier<UsageEventsState> {
  UsageEventsRepository(
    this._ref, {
    RestClient Function(String baseUrl, String apiKey)? clientFactory,
    Duration liveDebounce = const Duration(milliseconds: 1500),
    Duration? liveMinInterval,
  })  : _clientFactory = clientFactory ?? _defaultRestClient,
        _liveGate = LiveRefreshGate(
          debounce: liveDebounce,
          minInterval: liveMinInterval ??
              (liveDebounce < const Duration(milliseconds: 250)
                  ? liveDebounce
                  : const Duration(seconds: 4)),
        ),
        super(const UsageEventsState()) {
    _ref.listen<ActiveConnection>(activeConnectionProvider, (prev, next) {
      if (prev?.endpointKey != next.endpointKey) {
        _handleSettingsChanged();
      }
    });
  }

  static RestClient _defaultRestClient(String baseUrl, String apiKey) =>
      RestClient(baseUrl: baseUrl, apiKey: apiKey);

  final Ref _ref;
  final RestClient Function(String baseUrl, String apiKey) _clientFactory;
  final LiveRefreshGate _liveGate;
  static const int _pageSize = 50;
  int _seq = 0;
  String? _lastFacetScope;
  DateTime? _facetLoadedAt;
  bool _inFlightNonSilent = false;
  bool _pageVisible = false;
  bool _nearTop = true;
  bool _dirtyWhileHidden = false;
  PageAutoRefreshInterval _autoRefreshInterval = PageAutoRefreshInterval.off;
  Timer? _pollTimer;

  bool get isPageVisible => _pageVisible;
  PageAutoRefreshInterval get autoRefreshInterval => _autoRefreshInterval;

  ActiveConnection get _conn => _ref.read(activeConnectionProvider);

  void _setPendingCount(int value) {
    if (!mounted) return;
    try {
      final ctrl = _ref.read(recordsPendingNewCountProvider.notifier);
      if (ctrl.state != value) {
        ctrl.state = value;
      }
    } catch (_) {}
  }

  void _syncAutoRefreshProvider(PageAutoRefreshInterval value) {
    if (!mounted) return;
    try {
      final ctrl = _ref.read(recordsAutoRefreshProvider.notifier);
      if (ctrl.state != value) {
        ctrl.state = value;
      }
    } catch (_) {}
  }

  /// 开启或关闭调用记录页定时自动刷新；仅在页面可见时运行，离开页面自动失效。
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
      if (state.query.range == UsageEventsRange.custom) return;
      if (!_nearTop) return;
      unawaited(refresh(silent: true));
    });
  }

  @override
  void dispose() {
    _seq++;
    _liveGate.dispose();
    _pollTimer?.cancel();
    UiInteractionGate.instance.cancelPending('events_silent');
    super.dispose();
  }

  void _handleSettingsChanged() {
    _seq++;
    _inFlightNonSilent = false;
    _liveGate.cancelPending();
    _pollTimer?.cancel();
    _pollTimer = null;
    _setPendingCount(0);
    UiInteractionGate.instance.cancelPending('events_silent');
    _lastFacetScope = null;
    _facetLoadedAt = null;
    _dirtyWhileHidden = false;
    final wasInitialized = state.initialized;
    // 切换服务端地址/密钥或演示模式时立即清空旧环境缓存，避免跨环境串数据。
    state = const UsageEventsState();
    if (_pageVisible) {
      unawaited(refresh(forceFacets: true));
    } else if (wasInitialized) {
      _dirtyWhileHidden = true;
    }
  }

  /// 记录调用记录页是否处于可见状态；隐藏时自动关闭定时刷新，回到页面且有新上报或未初始化时加载一次。
  void setPageVisible(bool visible) {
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
    final hasPending = _ref.read(recordsPendingNewCountProvider) > 0;
    if (!state.initialized) {
      unawaited(ensureLoaded());
    } else if ((_dirtyWhileHidden || hasPending) &&
        !_inFlightNonSilent &&
        !_liveGate.isInFlight) {
      _dirtyWhileHidden = false;
      unawaited(refresh(silent: true));
    }
  }

  /// 应用从后台回到前台时：若已开启定时刷新或期间有新记录，按需补刷一次。
  void onAppResumed() {
    if (!mounted || !_pageVisible || !state.initialized) return;
    if (state.query.range == UsageEventsRange.custom) return;
    if (!_nearTop) {
      _dirtyWhileHidden = true;
      return;
    }
    if (_autoRefreshInterval.isEnabled ||
        _dirtyWhileHidden ||
        _ref.read(recordsPendingNewCountProvider) > 0) {
      _dirtyWhileHidden = false;
      unawaited(refresh(silent: true));
    }
  }

  /// 记录列表是否位于顶部附近；用户向下浏览历史时定时刷新也不强行跳顶打断阅读。
  void setNearTop(bool nearTop) {
    _nearTop = nearTop;
  }

  /// 接收 WebSocket 推送的 usage_updated 轻量事件：不自动拉取列表，仅累计待刷新计数供轻提示展示。
  void onUsageUpdated({
    required String machineId,
    List<String> agents = const [],
    int accepted = 1,
  }) {
    final c = _conn;
    if (!c.canRequestApi) return;
    final q = state.query;
    // 自定义历史区间属于静态时间窗，不提示刷新。
    if (q.range == UsageEventsRange.custom) return;
    if (q.machineId.isNotEmpty &&
        machineId.isNotEmpty &&
        q.machineId != machineId) {
      return;
    }
    if (q.agent.isNotEmpty &&
        agents.isNotEmpty &&
        !agents.contains(q.agent.trim().toLowerCase())) {
      return;
    }
    if (!_pageVisible || !state.initialized) {
      _dirtyWhileHidden = true;
      return;
    }
    final delta = accepted > 0 ? accepted : 1;
    final cur = _ref.read(recordsPendingNewCountProvider);
    _setPendingCount(cur + delta);
  }

  /// 设备被删除后清理失效筛选与本地明细，并在页面已加载时静默刷新。
  void onMachineDeleted(String machineId) {
    final mid = machineId.trim();
    if (mid.isEmpty) return;
    _liveGate.cancelPending();
    UiInteractionGate.instance.cancelPending('events_silent');
    _setPendingCount(0);
    final nextQuery = state.query.machineId == mid
        ? state.query.copyWith(machineId: '')
        : state.query;
    final nextItems =
        state.items.where((e) => e.machineId != mid).toList();
    state = state.copyWith(
      query: nextQuery,
      items: nextItems,
      pendingNewCount: 0,
    );
    if (!state.initialized || !_conn.canRequestApi) return;
    if (!_pageVisible) {
      _dirtyWhileHidden = true;
      return;
    }
    unawaited(refresh(forceFacets: true, silent: true));
  }

  Future<void> ensureLoaded() async {
    if (state.initialized || state.loading) return;
    await refresh();
  }

  Future<void> setQuery(UsageEventsQueryState next) async {
    _liveGate.cancelPending();
    UiInteractionGate.instance.cancelPending('events_silent');
    _dirtyWhileHidden = false;
    _setPendingCount(0);
    state = state.copyWith(query: next, pendingNewCount: 0);
    await refresh();
  }

  Future<void> resetFilters() async {
    await setQuery(const UsageEventsQueryState());
  }

  Future<void> refresh({bool forceFacets = false, bool silent = false}) async {
    final c = _conn;
    if (!c.demoMode && !c.canRequestApi) {
      _seq++;
      _inFlightNonSilent = false;
      if (c.isLocalMode && c.isStarting) {
        state = UsageEventsState(
          query: state.query,
          loading: true,
          initialized: false,
        );
      } else {
        state = UsageEventsState(
          query: state.query,
          initialized: true,
          error: c.isLocalMode ? c.error : null,
        );
      }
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
      UiInteractionGate.instance.cancelPending('events_silent');
      _inFlightNonSilent = true;
    }

    final seq = ++_seq;
    _dirtyWhileHidden = false;
    if (!silent) {
      state = state.copyWith(loading: true, pendingNewCount: 0, clearError: true);
    }

    try {
      if (c.demoMode) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        if (!mounted || seq != _seq) return;
        _setPendingCount(0);
        final demo = demoUsageEventsPage(state.query);
        state = state.copyWith(
          items: demo.items,
          total: demo.total ?? demo.items.length,
          summary: demo.summary,
          nextCursor: demo.nextCursor,
          hasMore: demo.hasMore,
          availableModels: const [
            'claude-opus-4-6',
            'claude-sonnet-4-6',
            'gpt-5-4',
            'gemini-2.5-pro',
            'deepseek-v4-flash',
          ],
          availableAgents: const [
            'claude',
            'codex',
            'antigravity',
            'opencode',
            'pi',
          ],
          loading: false,
          loadingMore: false,
          initialized: true,
          clearError: true,
        );
        return;
      }

      final client = _clientFactory(c.baseUrl, c.apiKey);
      final q = state.query;
      final (from, to) = q.window();
      final facetScope =
          '${c.cacheScope}|${q.range.name}|${q.customFrom?.toIso8601String() ?? ''}|${q.customTo?.toIso8601String() ?? ''}|${q.machineId}|${q.agent}';
      final needFacets = forceFacets ||
          _lastFacetScope != facetScope ||
          _facetLoadedAt == null ||
          DateTime.now().difference(_facetLoadedAt!) >
              const Duration(minutes: 3);

      final eventsFuture = client.fetchUsageEvents(
        from: from,
        to: to,
        machineId: q.machineId,
        agent: q.agent,
        model: q.model,
        sessionId: q.sessionId,
        query: q.query,
        limit: _pageSize,
      );

      Future<List<String>>? modelsFuture;
      Future<List<String>>? agentsFuture;
      if (needFacets) {
        final now = DateTime.now();
        final facetFrom = from ?? DateTime(2024, 1, 1);
        final facetTo = to ?? now;
        modelsFuture = client
            .fetchUsageBreakdown(
              from: facetFrom,
              to: facetTo,
              groupBy: 'model',
              machineId: q.machineId.isEmpty ? null : q.machineId,
              agent: q.agent.isEmpty ? null : q.agent,
            )
            .then(
              (bd) => bd.groups
                  .map((g) => g.key.trim())
                  .where((k) => k.isNotEmpty && k != 'unknown')
                  .toList(),
            )
            .catchError((_) => state.availableModels);
        agentsFuture = client
            .fetchUsageBreakdown(
              from: facetFrom,
              to: facetTo,
              groupBy: 'agent',
              machineId: q.machineId.isEmpty ? null : q.machineId,
            )
            .then(
              (bd) => bd.groups
                  .map((g) => g.key.trim().toLowerCase())
                  .where((k) => k.isNotEmpty)
                  .toList(),
            )
            .catchError((_) => state.availableAgents);
      }

      final page = await eventsFuture;
      final models =
          modelsFuture != null ? await modelsFuture : state.availableModels;
      final agents =
          agentsFuture != null ? await agentsFuture : state.availableAgents;

      if (!mounted || seq != _seq) return;
      _setPendingCount(0);
      if (needFacets) {
        _lastFacetScope = facetScope;
        _facetLoadedAt = DateTime.now();
      }
      final nextState = state.copyWith(
        items: page.items,
        total: page.total ?? page.items.length,
        summary: page.summary,
        nextCursor: page.nextCursor,
        hasMore: page.hasMore,
        availableModels: models,
        availableAgents: agents,
        loading: false,
        loadingMore: false,
        initialized: true,
        pendingNewCount: 0,
        clearError: true,
      );
      if (silent) {
        if (_sameUsageEventsState(state, nextState)) {
          return;
        }
        UiInteractionGate.instance.runWhenIdle('events_silent', () {
          if (!mounted || seq != _seq) return;
          state = nextState;
        });
      } else {
        state = nextState;
      }
    } catch (e) {
      if (!mounted || seq != _seq) return;
      if (silent) {
        return;
      }
      state = state.copyWith(
        loading: false,
        loadingMore: false,
        initialized: true,
        error: e.toString(),
      );
    } finally {
      if (acquiredSilentGate) {
        _liveGate.markCompleted(
          onPending: () {
            if (!mounted || !_pageVisible || !_nearTop) return;
            unawaited(refresh(silent: true));
          },
        );
      } else if (!silent && seq == _seq) {
        _inFlightNonSilent = false;
        _liveGate.markExternalRefreshCompleted();
        if (_dirtyWhileHidden && _pageVisible && _nearTop && mounted) {
          _dirtyWhileHidden = false;
          _liveGate.schedule(() {
            if (!mounted || !_pageVisible || !_nearTop) return;
            unawaited(refresh(silent: true));
          });
        }
      }
    }
  }

  Future<void> loadMore() async {
    if (state.loading ||
        state.loadingMore ||
        !state.hasMore ||
        state.nextCursor.isEmpty) {
      return;
    }
    final c = _conn;
    if (!c.canRequestApi) return;

    final seq = _seq;
    state = state.copyWith(loadingMore: true, clearError: true);
    try {
      final client = _clientFactory(c.baseUrl, c.apiKey);
      final q = state.query;
      final (from, to) = q.window();
      final page = await client.fetchUsageEvents(
        from: from,
        to: to,
        machineId: q.machineId,
        agent: q.agent,
        model: q.model,
        sessionId: q.sessionId,
        query: q.query,
        limit: _pageSize,
        cursor: state.nextCursor,
      );
      if (!mounted || seq != _seq) return;
      state = state.copyWith(
        items: [...state.items, ...page.items],
        total: page.total ?? state.total,
        summary: page.summary ?? state.summary,
        nextCursor: page.nextCursor,
        hasMore: page.hasMore,
        loadingMore: false,
      );
    } catch (e) {
      if (!mounted || seq != _seq) return;
      state = state.copyWith(loadingMore: false, error: e.toString());
    }
  }
}

final usageEventsRepositoryProvider =
    StateNotifierProvider<UsageEventsRepository, UsageEventsState>((ref) {
  return UsageEventsRepository(ref);
});

bool _sameUsageEventsState(UsageEventsState a, UsageEventsState b) {
  if (a.total != b.total ||
      a.hasMore != b.hasMore ||
      a.nextCursor != b.nextCursor ||
      a.pendingNewCount != b.pendingNewCount ||
      a.items.length != b.items.length ||
      a.availableModels.length != b.availableModels.length ||
      a.availableAgents.length != b.availableAgents.length) {
    return false;
  }
  final sa = a.summary;
  final sb = b.summary;
  if ((sa == null) != (sb == null)) return false;
  if (sa != null && sb != null) {
    if (sa.realUsage != sb.realUsage ||
        sa.eventCount != sb.eventCount ||
        sa.estimatedCostUsd != sb.estimatedCostUsd ||
        sa.cacheHitTokens != sb.cacheHitTokens ||
        sa.avgTtftMs != sb.avgTtftMs ||
        sa.avgTps != sb.avgTps) {
      return false;
    }
  }
  for (var i = 0; i < a.items.length; i++) {
    final ia = a.items[i];
    final ib = b.items[i];
    if (ia.dedupeKey != ib.dedupeKey ||
        ia.realUsage != ib.realUsage ||
        ia.durationMs != ib.durationMs ||
        ia.ttftMs != ib.ttftMs) {
      return false;
    }
  }
  for (var i = 0; i < a.availableModels.length; i++) {
    if (a.availableModels[i] != b.availableModels[i]) return false;
  }
  for (var i = 0; i < a.availableAgents.length; i++) {
    if (a.availableAgents[i] != b.availableAgents[i]) return false;
  }
  return true;
}

/// 跨页下钻桥接：从用量分析或会话详情直达调用记录页并预填筛选条件。
void navigateToRequestRecords(
  BuildContext context,
  WidgetRef ref, {
  UsageEventsRange range = UsageEventsRange.day1,
  DateTime? customFrom,
  DateTime? customTo,
  String? customDateLabel,
  String machineId = '',
  String agent = '',
  String model = '',
  String sessionId = '',
  String sessionLabel = '',
  String query = '',
}) {
  unawaited(
    ref.read(usageEventsRepositoryProvider.notifier).setQuery(
          UsageEventsQueryState(
            range: range,
            customFrom: customFrom,
            customTo: customTo,
            customDateLabel: customDateLabel,
            machineId: machineId.trim(),
            agent: agent.trim().toLowerCase(),
            model: model.trim(),
            sessionId: sessionId.trim(),
            sessionLabel: sessionLabel.trim(),
            query: query.trim(),
          ),
        ),
  );
  if (MediaQuery.sizeOf(context).width >= 720) {
    context.go('/records');
  } else {
    context.push('/mobile-records');
  }
}

UsageEventsPage demoUsageEventsPage(UsageEventsQueryState q) {
  final now = DateTime.now();
  final all = <UsageEventItem>[
    UsageEventItem(
      dedupeKey: 'm-thinkbook:claude:msg_01DemoCallA',
      machineId: 'm-thinkbook',
      machineName: 'ThinkPad-X1',
      agent: 'claude',
      model: 'claude-opus-4-6',
      sessionId: 'sess-demo-ag-1',
      sessionTitle: '前端极简控制台重构与调用记录页',
      cwd: '/home/dev/projects/agent-status',
      occurredAt: now.subtract(const Duration(minutes: 2, seconds: 14)),
      inputTokens: 1840,
      outputTokens: 1260,
      cacheWriteTokens: 4200,
      cacheWrite1hTokens: 1200,
      cacheHitTokens: 64200,
      realUsage: 71500,
      contextTokens: 70240,
      effectiveOutput: 1260,
      cacheHitRate: 64200 / (1840 + 4200 + 64200),
      estimatedCostUsd: 0.1045,
      cacheSavedUsd: 0.2889,
      costSource: 'estimated',
      priced: true,
      durationMs: 4280,
      tps: 1260 / 4.28,
      tpsMode: 'whole',
      isTurnStart: true,
    ),
    UsageEventItem(
      dedupeKey: 'm-workstation:codex:rollout_01DemoCallB',
      machineId: 'm-workstation',
      machineName: 'Mac-Studio',
      agent: 'codex',
      model: 'gpt-5-4',
      sessionId: 'sess-demo-codex-2',
      sessionTitle: '优化 SQLite 游标分页与索引',
      cwd: '/Users/dev/agent-status',
      occurredAt: now.subtract(const Duration(minutes: 5, seconds: 42)),
      inputTokens: 3200,
      outputTokens: 980,
      reasoningTokens: 1450,
      cacheHitTokens: 48600,
      realUsage: 52780,
      cacheHitRate: 48600 / (3200 + 48600),
      estimatedCostUsd: 0.0566,
      costSource: 'estimated',
      priced: true,
    ),
    UsageEventItem(
      dedupeKey: 'm-linux:opencode:oc_msg_03DemoCallC',
      machineId: 'm-linux',
      machineName: 'Dev-Linux',
      agent: 'opencode',
      model: 'claude-sonnet-4-6',
      sessionId: 'sess-demo-oc-3',
      sessionTitle: '自动补齐 OpenAPI 契约与回归用例',
      cwd: '/srv/workspace/api-gateway',
      occurredAt: now.subtract(const Duration(minutes: 11, seconds: 8)),
      inputTokens: 960,
      outputTokens: 640,
      cacheWriteTokens: 1800,
      cacheHitTokens: 31200,
      realUsage: 34600,
      cacheHitRate: 31200 / (960 + 1800 + 31200),
      estimatedCostUsd: 0.0289,
      costSource: 'reported',
      priced: true,
      durationMs: 2150,
      isTurnStart: true,
    ),
    UsageEventItem(
      dedupeKey: 'm-thinkbook:antigravity:ag_04DemoCallD',
      machineId: 'm-thinkbook',
      machineName: 'ThinkPad-X1',
      agent: 'antigravity',
      model: 'gemini-2.5-pro',
      sessionId: 'sess-demo-ag-sub1',
      parentSessionId: 'sess-demo-ag-1',
      sessionTitle: '前端极简控制台重构 · 布局核验子任务',
      cwd: '/home/dev/projects/agent-status',
      occurredAt: now.subtract(const Duration(minutes: 18, seconds: 31)),
      inputTokens: 14500,
      outputTokens: 2180,
      reasoningTokens: 3100,
      cacheHitTokens: 198000,
      realUsage: 214680,
      contextTokens: 212500,
      effectiveOutput: 5280,
      cacheHitRate: 198000 / (14500 + 198000),
      estimatedCostUsd: 0.1651,
      cacheSavedUsd: 0.4455,
      costSource: 'estimated',
      priced: true,
      promptTier: 2,
      durationMs: 6840,
      ttftMs: 1120,
      streamingMs: 5720,
      tps: 5280 / 5.72,
      tpsMode: 'stream',
    ),
    UsageEventItem(
      dedupeKey: 'm-linux:pi:pi_05DemoCallE',
      machineId: 'm-linux',
      machineName: 'Dev-Linux',
      agent: 'pi',
      model: 'deepseek-v4-flash',
      sessionId: 'sess-demo-pi-5',
      sessionTitle: '批量日志清洗脚本',
      cwd: '/srv/workspace/scripts',
      occurredAt: now.subtract(const Duration(minutes: 27, seconds: 19)),
      inputTokens: 620,
      outputTokens: 410,
      cacheHitTokens: 54000,
      realUsage: 55030,
      cacheHitRate: 54000 / (620 + 54000),
      estimatedCostUsd: 0.0017,
      costSource: 'estimated',
      priced: true,
      isTurnStart: true,
    ),
  ];

  final kw = q.query.trim().toLowerCase();
  final (from, to) = q.window(now);
  final filtered = all.where((e) {
    if (from != null && e.occurredAt != null && e.occurredAt!.isBefore(from)) {
      return false;
    }
    if (to != null && e.occurredAt != null && e.occurredAt!.isAfter(to)) {
      return false;
    }
    if (q.machineId.isNotEmpty && e.machineId != q.machineId) return false;
    if (q.agent.isNotEmpty && e.agent.toLowerCase() != q.agent.toLowerCase()) {
      return false;
    }
    if (q.model.isNotEmpty && e.model != q.model) return false;
    if (q.sessionId.isNotEmpty &&
        e.sessionId != q.sessionId &&
        e.parentSessionId != q.sessionId) {
      return false;
    }
    if (kw.isNotEmpty) {
      final hay =
          '${e.model} ${e.agent} ${e.displayMachine} ${e.sessionTitle} ${e.cwd} ${e.sessionId}'
              .toLowerCase();
      if (!hay.contains(kw)) return false;
    }
    return true;
  }).toList();

  var inSum = 0;
  var outSum = 0;
  var reasonSum = 0;
  var cwSum = 0;
  var chSum = 0;
  var costSum = 0.0;
  var savedSum = 0.0;
  var allPriced = true;
  var ttftSum = 0;
  var ttftCnt = 0;
  var streamOut = 0;
  var streamMs = 0;
  var streamCnt = 0;
  var wholeOut = 0;
  var wholeMs = 0;
  var wholeCnt = 0;
  double? peakTps;
  for (final e in filtered) {
    inSum += e.inputTokens;
    outSum += e.outputTokens;
    reasonSum += e.reasoningTokens;
    cwSum += e.cacheWriteTokens;
    chSum += e.cacheHitTokens;
    if (e.priced && e.estimatedCostUsd != null) {
      costSum += e.estimatedCostUsd!;
    } else {
      allPriced = false;
    }
    if (e.cacheSavedUsd != null && e.cacheSavedUsd! > 0) {
      savedSum += e.cacheSavedUsd!;
    }
    if (e.ttftMs > 0) {
      ttftSum += e.ttftMs;
      ttftCnt++;
    }
    if (e.tps != null && e.tps! > 0) {
      if (e.tpsMode == 'stream' && e.streamingMs > 0) {
        streamOut += e.outputTotal;
        streamMs += e.streamingMs;
        streamCnt++;
        if (peakTps == null || e.tps! > peakTps) peakTps = e.tps;
      } else if (e.durationMs > 0) {
        wholeOut += e.outputTotal;
        wholeMs += e.durationMs;
        wholeCnt++;
      }
    }
  }
  final realSum = inSum + outSum + cwSum + chSum;
  final den = inSum + cwSum + chSum;
  final avgTps = streamMs > 0
      ? streamOut * 1000.0 / streamMs
      : (wholeMs > 0 ? wholeOut * 1000.0 / wholeMs : null);
  final tpsMode = streamMs > 0 ? 'stream' : (wholeMs > 0 ? 'whole' : '');
  return UsageEventsPage(
    items: filtered,
    limit: 50,
    hasMore: false,
    total: filtered.length,
    summary: UsageMetrics(
      inputTokens: inSum,
      outputTokens: outSum,
      reasoningTokens: reasonSum,
      cacheWriteTokens: cwSum,
      cacheHitTokens: chSum,
      realUsage: realSum,
      cacheHitRate: den > 0 ? chSum / den : null,
      estimatedCostUsd: costSum,
      cacheSavedUsd: savedSum > 0 ? savedSum : null,
      eventCount: filtered.length,
      priced: allPriced,
      avgTtftMs: ttftCnt > 0 ? (ttftSum / ttftCnt).round() : null,
      p50TtftMs: ttftCnt > 0 ? (ttftSum / ttftCnt).round() : null,
      p90TtftMs: ttftCnt > 0 ? (ttftSum / ttftCnt).round() : null,
      ttftCount: ttftCnt,
      avgTps: avgTps,
      peakTps: peakTps,
      tpsMode: tpsMode,
      tpsCount: streamCnt > 0 ? streamCnt : wholeCnt,
    ),
  );
}
