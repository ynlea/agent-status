import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../domain/models.dart';
import '../api/rest_client.dart';
import '../prefs/active_connection.dart';

enum SessionHistoryRange { all, today, day7, day30 }

/// 控制「会话」页默认展示模式：false = 实时活跃（默认），true = 全部历史。
final sessionsPreferHistoryProvider = StateProvider<bool>((ref) => false);

class SessionHistoryQueryState {
  const SessionHistoryQueryState({
    this.query = '',
    this.machineId = '',
    this.agent = '',
    this.range = SessionHistoryRange.all,
    this.customFrom,
    this.customTo,
    this.customDateLabel,
    this.sort = 'last_at',
    this.rollupSubagents = true,
  });

  final String query;
  final String machineId;
  final String agent;
  final SessionHistoryRange range;
  final DateTime? customFrom;
  final DateTime? customTo;
  final String? customDateLabel;
  final String sort; // last_at | real_usage | cost | duration | tps
  final bool rollupSubagents;

  bool get hasCustomDate => customFrom != null || customTo != null;

  SessionHistoryQueryState copyWith({
    String? query,
    String? machineId,
    String? agent,
    SessionHistoryRange? range,
    DateTime? customFrom,
    DateTime? customTo,
    String? customDateLabel,
    bool clearCustomDate = false,
    String? sort,
    bool? rollupSubagents,
  }) {
    return SessionHistoryQueryState(
      query: query ?? this.query,
      machineId: machineId ?? this.machineId,
      agent: agent ?? this.agent,
      range: range ?? this.range,
      customFrom: clearCustomDate ? null : (customFrom ?? this.customFrom),
      customTo: clearCustomDate ? null : (customTo ?? this.customTo),
      customDateLabel:
          clearCustomDate ? null : (customDateLabel ?? this.customDateLabel),
      sort: sort ?? this.sort,
      rollupSubagents: rollupSubagents ?? this.rollupSubagents,
    );
  }

  (DateTime?, DateTime?) window([DateTime? now]) {
    if (customFrom != null || customTo != null) {
      return (customFrom, customTo);
    }
    final n = now ?? DateTime.now();
    switch (range) {
      case SessionHistoryRange.all:
        return (null, null);
      case SessionHistoryRange.today:
        return (DateTime(n.year, n.month, n.day), n);
      case SessionHistoryRange.day7:
        return (n.subtract(const Duration(days: 7)), n);
      case SessionHistoryRange.day30:
        return (n.subtract(const Duration(days: 30)), n);
    }
  }
}

class SessionHistoryState {
  const SessionHistoryState({
    this.query = const SessionHistoryQueryState(),
    this.items = const [],
    this.total = 0,
    this.hasMore = false,
    this.loading = false,
    this.loadingMore = false,
    this.initialized = false,
    this.error,
  });

  final SessionHistoryQueryState query;
  final List<SessionHistoryItem> items;
  final int total;
  final bool hasMore;
  final bool loading;
  final bool loadingMore;
  final bool initialized;
  final String? error;

  SessionHistoryState copyWith({
    SessionHistoryQueryState? query,
    List<SessionHistoryItem>? items,
    int? total,
    bool? hasMore,
    bool? loading,
    bool? loadingMore,
    bool? initialized,
    String? error,
    bool clearError = false,
  }) {
    return SessionHistoryState(
      query: query ?? this.query,
      items: items ?? this.items,
      total: total ?? this.total,
      hasMore: hasMore ?? this.hasMore,
      loading: loading ?? this.loading,
      loadingMore: loadingMore ?? this.loadingMore,
      initialized: initialized ?? this.initialized,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

class SessionHistoryRepository extends StateNotifier<SessionHistoryState> {
  SessionHistoryRepository(
    this._ref, {
    RestClient Function(String baseUrl, String apiKey)? clientFactory,
  })  : _clientFactory = clientFactory ?? _defaultRestClient,
        super(const SessionHistoryState()) {
    _ref.listen<ActiveConnection>(activeConnectionProvider, (prev, next) {
      if (prev?.endpointKey != next.endpointKey) {
        final shouldReload =
            _hasLoadIntent || state.initialized || state.loading;
        _seq++;
        // 切换模式或连接端点时立即清空旧环境历史记录，并在曾加载过该页时跨 starting/error 自动补刷。
        state = SessionHistoryState(
          query: state.query.copyWith(machineId: ''),
        );
        if (shouldReload) {
          unawaited(refresh());
        }
      }
    });
  }

  static RestClient _defaultRestClient(String baseUrl, String apiKey) =>
      RestClient(baseUrl: baseUrl, apiKey: apiKey);

  final Ref _ref;
  final RestClient Function(String baseUrl, String apiKey) _clientFactory;
  static const int _pageSize = 30;
  int _seq = 0;
  bool _hasLoadIntent = false;

  ActiveConnection get _conn => _ref.read(activeConnectionProvider);

  Future<void> ensureLoaded() async {
    _hasLoadIntent = true;
    if (state.initialized || state.loading) return;
    await refresh();
  }

  Future<void> setQuery(SessionHistoryQueryState next) async {
    _hasLoadIntent = true;
    state = state.copyWith(query: next);
    await refresh();
  }

  /// 设备被删除后移除对应历史会话并清理失效设备筛选。
  void onMachineDeleted(String machineId) {
    final mid = machineId.trim();
    if (mid.isEmpty) return;
    final nextQuery = state.query.machineId == mid
        ? state.query.copyWith(machineId: '')
        : state.query;
    final nextItems =
        state.items.where((e) => e.machineId != mid).toList();
    final removed = state.items.length - nextItems.length;
    state = state.copyWith(
      query: nextQuery,
      items: nextItems,
      total: state.total > 0
          ? (state.total - removed).clamp(0, state.total)
          : state.total,
    );
    if (state.initialized && _conn.canRequestApi) {
      unawaited(refresh());
    }
  }

  Future<void> refresh() async {
    _hasLoadIntent = true;
    final c = _conn;
    final seq = ++_seq;
    final endpointKey = c.endpointKey;
    if (c.demoMode) {
      state = state.copyWith(loading: true, clearError: true);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      if (!mounted || seq != _seq) return;
      final page = demoSessionHistoryPage(state.query);
      state = state.copyWith(
        items: page.items,
        total: page.total,
        hasMore: page.hasMore,
        loading: false,
        loadingMore: false,
        initialized: true,
        clearError: true,
      );
      return;
    }
    if (!c.canRequestApi) {
      if (c.isLocalMode && c.isStarting) {
        state = SessionHistoryState(
          query: state.query,
          loading: true,
          initialized: false,
        );
      } else {
        state = SessionHistoryState(
          query: state.query,
          initialized: true,
          error: c.isLocalMode ? c.error : null,
        );
      }
      return;
    }
    state = state.copyWith(loading: true, clearError: true);

    try {
      final client = _clientFactory(c.baseUrl, c.apiKey);
      final q = state.query;
      final (from, to) = q.window();
      final page = await client.fetchSessionHistory(
        query: q.query,
        machineId: q.machineId,
        agent: q.agent,
        from: from,
        to: to,
        sort: q.sort,
        rollupSubagents: q.rollupSubagents,
        limit: _pageSize,
        offset: 0,
      );
      if (!mounted ||
          seq != _seq ||
          _ref.read(activeConnectionProvider).endpointKey != endpointKey) {
        return;
      }
      state = state.copyWith(
        items: page.items,
        total: page.total,
        hasMore: page.hasMore,
        loading: false,
        loadingMore: false,
        initialized: true,
        clearError: true,
      );
    } catch (e) {
      if (!mounted || seq != _seq) return;
      state = state.copyWith(
        loading: false,
        loadingMore: false,
        initialized: true,
        error: e.toString(),
      );
    }
  }

  Future<void> loadMore() async {
    if (state.loading || state.loadingMore || !state.hasMore) return;
    final c = _conn;
    if (!c.canRequestApi) return;
    final seq = _seq;
    state = state.copyWith(loadingMore: true, clearError: true);
    try {
      final client = _clientFactory(c.baseUrl, c.apiKey);
      final q = state.query;
      final (from, to) = q.window();
      final page = await client.fetchSessionHistory(
        query: q.query,
        machineId: q.machineId,
        agent: q.agent,
        from: from,
        to: to,
        sort: q.sort,
        rollupSubagents: q.rollupSubagents,
        limit: _pageSize,
        offset: state.items.length,
      );
      if (seq != _seq) return;
      state = state.copyWith(
        items: [...state.items, ...page.items],
        total: page.total,
        hasMore: page.hasMore,
        loadingMore: false,
      );
    } catch (e) {
      if (seq != _seq) return;
      state = state.copyWith(loadingMore: false, error: e.toString());
    }
  }
}

final sessionHistoryRepositoryProvider =
    StateNotifierProvider<SessionHistoryRepository, SessionHistoryState>((ref) {
  return SessionHistoryRepository(ref);
});

/// 跨页下钻桥接：从总览或用量图表点击渠道、日期、项目、模型后，直接带条件跳转到历史会话页。
void navigateToFilteredHistory(
  BuildContext context,
  WidgetRef ref, {
  String query = '',
  String machineId = '',
  String agent = '',
  SessionHistoryRange range = SessionHistoryRange.all,
  DateTime? customFrom,
  DateTime? customTo,
  String? customDateLabel,
  String sort = 'last_at',
}) {
  ref.read(sessionsPreferHistoryProvider.notifier).state = true;
  unawaited(
    ref.read(sessionHistoryRepositoryProvider.notifier).setQuery(
          SessionHistoryQueryState(
            query: query.trim(),
            machineId: machineId.trim(),
            agent: agent.trim().toLowerCase(),
            range: range,
            customFrom: customFrom,
            customTo: customTo,
            customDateLabel: customDateLabel,
            sort: sort,
            rollupSubagents: true,
          ),
        ),
  );
  if (MediaQuery.sizeOf(context).width >= 720) {
    context.go('/sessions/history');
  } else {
    context.push('/history');
  }
}

SessionHistoryPage demoSessionHistoryPage(SessionHistoryQueryState q) {
  final now = DateTime.now();
  final all = <SessionHistoryItem>[
    SessionHistoryItem(
      machineId: 'm-thinkbook',
      machineName: 'ThinkPad-X1',
      agent: 'antigravity',
      sessionId: 'sess-demo-ag-1',
      title: '前端冷灰极客控制台重构与全量历史检索',
      cwd: '/home/dev/projects/agent-status',
      models: const ['gemini-2.5-pro', 'claude-sonnet-4-5'],
      firstAt: now.subtract(const Duration(hours: 2, minutes: 20)),
      lastAt: now.subtract(const Duration(minutes: 6)),
      durationSec: 4120,
      turnCount: 24,
      subagentCount: 3,
      metrics: const UsageMetrics(
        inputTokens: 920000,
        outputTokens: 118000,
        reasoningTokens: 42000,
        cacheWriteTokens: 210000,
        cacheHitTokens: 28400000,
        realUsage: 29690000,
        cacheHitRate: 0.961,
        estimatedCostUsd: 6.84,
        eventCount: 142,
        priced: true,
      ),
    ),
    SessionHistoryItem(
      machineId: 'm-thinkbook',
      machineName: 'ThinkPad-X1',
      agent: 'claude',
      sessionId: 'sess-demo-1',
      title: '多代理令牌统计与会话详情对齐',
      cwd: '/home/dev/projects/agent-status',
      models: const ['claude-sonnet-4-5', 'claude-haiku-4-5'],
      firstAt: now.subtract(const Duration(hours: 5)),
      lastAt: now.subtract(const Duration(minutes: 42)),
      durationSec: 2340,
      turnCount: 18,
      subagentCount: 2,
      metrics: const UsageMetrics(
        inputTokens: 620000,
        outputTokens: 82000,
        cacheWriteTokens: 160000,
        cacheHitTokens: 19800000,
        realUsage: 20662000,
        cacheHitRate: 0.962,
        estimatedCostUsd: 5.18,
        eventCount: 96,
        priced: true,
      ),
    ),
    SessionHistoryItem(
      machineId: 'm-macbook',
      machineName: 'Dev-Workstation',
      agent: 'codex',
      sessionId: 'sess-demo-2',
      title: '重构并发同步管线与 WSL 路径探测',
      cwd: r'C:\work\agent-status',
      models: const ['gpt-5-codex'],
      firstAt: now.subtract(const Duration(hours: 8)),
      lastAt: now.subtract(const Duration(hours: 3)),
      durationSec: 1620,
      turnCount: 12,
      subagentCount: 6,
      metrics: const UsageMetrics(
        inputTokens: 480000,
        outputTokens: 64000,
        reasoningTokens: 21000,
        cacheWriteTokens: 98000,
        cacheHitTokens: 11200000,
        realUsage: 11842000,
        cacheHitRate: 0.951,
        estimatedCostUsd: 3.42,
        eventCount: 68,
        priced: true,
      ),
    ),
    SessionHistoryItem(
      machineId: 'm-gpu-node',
      machineName: 'GPU-Node-01',
      agent: 'opencode',
      sessionId: 'sess-demo-3',
      title: '排查 Docker Compose 与代理缓存转发',
      cwd: '/srv/infra/edge-gateway',
      models: const ['deepseek-v4-pro', 'claude-opus-4-5'],
      firstAt: now.subtract(const Duration(days: 1, hours: 3)),
      lastAt: now.subtract(const Duration(days: 1, hours: 2)),
      durationSec: 1980,
      turnCount: 15,
      subagentCount: 4,
      metrics: const UsageMetrics(
        inputTokens: 310000,
        outputTokens: 44000,
        cacheWriteTokens: 76000,
        cacheHitTokens: 7420000,
        realUsage: 7850000,
        cacheHitRate: 0.949,
        estimatedCostUsd: 2.15,
        eventCount: 54,
        priced: true,
      ),
    ),
    SessionHistoryItem(
      machineId: 'm-macbook',
      machineName: 'Dev-Workstation',
      agent: 'gemini',
      sessionId: 'sess-demo-4',
      title: 'SQLite WAL 并发性能压测与 FTS5 索引评估',
      cwd: r'C:\work\telemetry-bench',
      models: const ['gemini-2.5-flash'],
      firstAt: now.subtract(const Duration(days: 2, hours: 4)),
      lastAt: now.subtract(const Duration(days: 2, hours: 3)),
      durationSec: 940,
      turnCount: 9,
      subagentCount: 0,
      metrics: const UsageMetrics(
        inputTokens: 185000,
        outputTokens: 29000,
        cacheWriteTokens: 32000,
        cacheHitTokens: 3910000,
        realUsage: 4156000,
        cacheHitRate: 0.946,
        estimatedCostUsd: 0.68,
        eventCount: 31,
        priced: true,
      ),
    ),
    SessionHistoryItem(
      machineId: 'm-thinkbook',
      machineName: 'ThinkPad-X1',
      agent: 'cline',
      sessionId: 'sess-demo-5',
      title: '批量更新 CI 发布流水线与 SHA256 校验脚本',
      cwd: '/home/dev/projects/release-tools',
      models: const ['claude-sonnet-4-5'],
      firstAt: now.subtract(const Duration(days: 3, hours: 2)),
      lastAt: now.subtract(const Duration(days: 3, hours: 1)),
      durationSec: 690,
      turnCount: 6,
      subagentCount: 1,
      metrics: const UsageMetrics(
        inputTokens: 120000,
        outputTokens: 19000,
        cacheWriteTokens: 24000,
        cacheHitTokens: 2480000,
        realUsage: 2643000,
        cacheHitRate: 0.945,
        estimatedCostUsd: 0.54,
        eventCount: 22,
        priced: true,
      ),
    ),
  ];

  final (from, to) = q.window(now);
  final kw = q.query.trim().toLowerCase();
  final filtered = all.where((it) {
    if (q.machineId.isNotEmpty && it.machineId != q.machineId) return false;
    if (q.agent.isNotEmpty && it.agent.toLowerCase() != q.agent.toLowerCase()) {
      return false;
    }
    if (from != null && it.lastAt != null && it.lastAt!.isBefore(from)) {
      return false;
    }
    if (to != null && it.lastAt != null && it.lastAt!.isAfter(to)) {
      return false;
    }
    if (kw.isNotEmpty) {
      final hay =
          '${it.title} ${it.cwd} ${it.models.join(' ')} ${it.machineName} ${it.sessionId} ${it.agent}'
              .toLowerCase();
      if (!hay.contains(kw)) return false;
    }
    return true;
  }).toList();

  filtered.sort((a, b) => switch (q.sort) {
        'real_usage' => b.metrics.realUsage.compareTo(a.metrics.realUsage),
        'cost' => (b.metrics.estimatedCostUsd ?? 0)
            .compareTo(a.metrics.estimatedCostUsd ?? 0),
        'duration' => b.durationSec.compareTo(a.durationSec),
        'tps' => () {
            final ta = a.metrics.avgTps;
            final tb = b.metrics.avgTps;
            if (ta == null && tb == null) return 0;
            if (ta == null) return 1;
            if (tb == null) return -1;
            return tb.compareTo(ta);
          }(),
        _ => (b.lastAt ?? DateTime(0)).compareTo(a.lastAt ?? DateTime(0)),
      });

  return SessionHistoryPage(
    items: filtered,
    total: filtered.length,
    limit: 30,
    offset: 0,
    hasMore: false,
  );
}
