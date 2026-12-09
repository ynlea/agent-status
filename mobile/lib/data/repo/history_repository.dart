import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models.dart';
import '../api/rest_client.dart';
import '../prefs/active_connection.dart';
import 'status_repository.dart';

class HistorySnapshot {
  const HistorySnapshot({
    this.entries = const [],
    this.loading = false,
    this.error,
  });

  final List<HistoryEntry> entries;
  final bool loading;
  final String? error;

  HistorySnapshot copyWith({
    List<HistoryEntry>? entries,
    bool? loading,
    String? error,
    bool clearError = false,
  }) {
    return HistorySnapshot(
      entries: entries ?? this.entries,
      loading: loading ?? this.loading,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

class HistoryRepository extends StateNotifier<HistorySnapshot> {
  HistoryRepository(this._ref) : super(const HistorySnapshot()) {
    _ref.listen<ActiveConnection>(activeConnectionProvider, (prev, next) {
      if (prev?.endpointKey != next.endpointKey) {
        _reqSeq++;
        _debounce?.cancel();
        state = const HistorySnapshot();
        unawaited(refresh());
      }
    });
    // 监听状态流转序号与会话状态指纹，确保现有会话从工作中变为已完成时也能及时刷新近期动态。
    _ref.listen<String>(
      statusRepositoryProvider.select(
        (s) => '${s.historyTriggerSeq}|${sessionStateSignature(s.sessions)}',
      ),
      (_, __) => scheduleRefresh(),
    );
    unawaited(refresh());
  }

  final Ref _ref;
  Timer? _debounce;
  int _reqSeq = 0;

  /// 防抖静默刷新，合并连续到达的 session_upsert 与 notification 推送。
  void scheduleRefresh({
    Duration delay = const Duration(milliseconds: 250),
  }) {
    _debounce?.cancel();
    _debounce = Timer(delay, () {
      if (!mounted) return;
      unawaited(refresh(silent: true));
    });
  }

  Future<void> refresh({bool silent = false}) async {
    final c = _ref.read(activeConnectionProvider);
    final seq = ++_reqSeq;
    final endpointKey = c.endpointKey;
    if (c.demoMode) {
      final status = _ref.read(statusRepositoryProvider);
      if (status.machines.isNotEmpty || status.machineDeletedSeq > 0) {
        final aliveIds = status.machines.map((m) => m.machineId).toSet();
        state = HistorySnapshot(
          entries: _demoHistory()
              .where((e) => aliveIds.contains(e.machineId))
              .toList(),
        );
      } else {
        state = HistorySnapshot(entries: _demoHistory());
      }
      return;
    }
    if (!c.canRequestApi) {
      state = HistorySnapshot(
        loading: c.isLocalMode && c.isStarting,
        error: c.isLocalMode ? c.error : null,
      );
      return;
    }
    if (!silent) {
      state = state.copyWith(loading: true, clearError: true);
    }
    try {
      final client = RestClient(baseUrl: c.baseUrl, apiKey: c.apiKey);
      final entries = await client.fetchHistory(limit: 80);
      if (!mounted ||
          seq != _reqSeq ||
          _ref.read(activeConnectionProvider).endpointKey != endpointKey) {
        return;
      }
      state = HistorySnapshot(entries: entries);
    } catch (e) {
      if (!mounted || seq != _reqSeq) return;
      state = state.copyWith(
        loading: false,
        error: state.entries.isEmpty ? e.toString() : null,
      );
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    super.dispose();
  }
}

final historyRepositoryProvider =
    StateNotifierProvider<HistoryRepository, HistorySnapshot>((ref) {
  return HistoryRepository(ref);
});

/// 单会话用量查询键。
class SessionUsageKey {
  const SessionUsageKey({
    required this.machineId,
    required this.agent,
    required this.sessionId,
  });

  final String machineId;
  final String agent;
  final String sessionId;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SessionUsageKey &&
          other.machineId == machineId &&
          other.agent == agent &&
          other.sessionId == sessionId;

  @override
  int get hashCode => Object.hash(machineId, agent, sessionId);
}

final sessionUsageProvider =
    FutureProvider.autoDispose.family<SessionUsageData, SessionUsageKey>(
  (ref, key) async {
    final c = ref.watch(activeConnectionProvider);
    if (c.demoMode) {
      return _demoSessionUsage(key);
    }
    if (!c.canRequestApi) {
      return SessionUsageData(
        machineId: key.machineId,
        agent: key.agent,
        sessionId: key.sessionId,
      );
    }
    final client = RestClient(baseUrl: c.baseUrl, apiKey: c.apiKey);
    try {
      return await client.fetchSessionUsage(
        machineId: key.machineId,
        agent: key.agent,
        sessionId: key.sessionId,
      );
    } catch (_) {
      // 兼容旧服务端尚未部署 /api/v1/usage/session 时降级为空数据，不影响详情正文阅读。
      return SessionUsageData(
        machineId: key.machineId,
        agent: key.agent,
        sessionId: key.sessionId,
      );
    }
  },
);

/// 单会话状态历史记录。
final sessionHistoryProvider =
    FutureProvider.autoDispose.family<List<HistoryEntry>, SessionUsageKey>(
  (ref, key) async {
    final c = ref.watch(activeConnectionProvider);
    // 订阅当前会话状态，流转时自动重新拉取该会话的状态记录。
    ref.watch(
      statusRepositoryProvider.select((snap) {
        for (final sess in snap.sessions) {
          if (sess.machineId == key.machineId &&
              sess.agent == key.agent &&
              sess.sessionId == key.sessionId) {
            return sess.state;
          }
        }
        return null;
      }),
    );
    if (c.demoMode) {
      return _demoHistory()
          .where((e) =>
              e.machineId == key.machineId && e.sessionId == key.sessionId)
          .toList();
    }
    if (!c.canRequestApi) return const [];
    final client = RestClient(baseUrl: c.baseUrl, apiKey: c.apiKey);
    try {
      return await client.fetchHistory(
        limit: 20,
        machineId: key.machineId,
        agent: key.agent,
        sessionId: key.sessionId,
      );
    } catch (_) {
      return const [];
    }
  },
);

/// 单设备近 7 天用量与代理分布。
class DeviceUsageSummary {
  const DeviceUsageSummary({
    required this.today,
    required this.weekTrend,
    required this.byAgent,
  });

  final UsageSummary today;
  final UsageBreakdown weekTrend;
  final UsageBreakdown byAgent;
}

final deviceUsageProvider =
    FutureProvider.autoDispose.family<DeviceUsageSummary, String>(
  (ref, machineId) async {
    final c = ref.watch(activeConnectionProvider);
    final now = DateTime.now();
    final dayStart = DateTime(now.year, now.month, now.day);
    final weekStart = dayStart.subtract(const Duration(days: 6));

    if (c.demoMode) {
      return _demoDeviceUsage(machineId, dayStart, weekStart, now);
    }
    if (!c.canRequestApi) {
      return DeviceUsageSummary(
        today: UsageSummary(
          from: dayStart,
          to: now,
          metrics: const UsageMetrics(),
        ),
        weekTrend: UsageBreakdown(
          from: weekStart,
          to: now,
          groupBy: 'day',
          groups: const [],
        ),
        byAgent: UsageBreakdown(
          from: weekStart,
          to: now,
          groupBy: 'agent',
          groups: const [],
        ),
      );
    }
    final client = RestClient(baseUrl: c.baseUrl, apiKey: c.apiKey);
    final results = await Future.wait([
      client.fetchUsageSummary(from: dayStart, to: now, machineId: machineId),
      client.fetchUsageBreakdown(
        from: weekStart,
        to: now,
        groupBy: 'day',
        machineId: machineId,
      ),
      client.fetchUsageBreakdown(
        from: weekStart,
        to: now,
        groupBy: 'agent',
        machineId: machineId,
      ),
    ]);
    return DeviceUsageSummary(
      today: results[0] as UsageSummary,
      weekTrend: results[1] as UsageBreakdown,
      byAgent: results[2] as UsageBreakdown,
    );
  },
);

/// 所有设备的今日用量映射（设备列表卡微进度条用）。
final machinesTodayUsageProvider =
    FutureProvider.autoDispose<Map<String, UsageMetrics>>((ref) async {
  final c = ref.watch(activeConnectionProvider);
  ref.watch(statusRepositoryProvider.select((st) => st.machineDeletedSeq));
  if (c.demoMode) {
    return const {
      'ThinkPad-X1': UsageMetrics(
        inputTokens: 820000,
        outputTokens: 96000,
        cacheHitTokens: 18500000,
        realUsage: 19416000,
        estimatedCostUsd: 5.42,
        cacheHitRate: 0.957,
        eventCount: 142,
        priced: true,
      ),
      'MacBook-Pro': UsageMetrics(
        inputTokens: 640000,
        outputTokens: 88000,
        cacheHitTokens: 15200000,
        realUsage: 15928000,
        estimatedCostUsd: 4.18,
        cacheHitRate: 0.959,
        eventCount: 118,
        priced: true,
      ),
      'Mac mini': UsageMetrics(
        inputTokens: 210000,
        outputTokens: 31000,
        cacheHitTokens: 6400000,
        realUsage: 6641000,
        estimatedCostUsd: 1.85,
        cacheHitRate: 0.968,
        eventCount: 64,
        priced: true,
      ),
      'Ubuntu-Server': UsageMetrics(
        inputTokens: 151322,
        outputTokens: 18823,
        cacheHitTokens: 3326048,
        realUsage: 3496193,
        estimatedCostUsd: 0.89,
        cacheHitRate: 0.956,
        eventCount: 44,
        priced: true,
      ),
    };
  }
  if (!c.canRequestApi) return const {};
  final now = DateTime.now();
  final from = DateTime(now.year, now.month, now.day);
  final client = RestClient(baseUrl: c.baseUrl, apiKey: c.apiKey);
  try {
    final bd = await client.fetchUsageBreakdown(
      from: from,
      to: now,
      groupBy: 'machine',
    );
    return {for (final g in bd.groups) g.key: g.metrics};
  } catch (_) {
    return const {};
  }
});

List<HistoryEntry> _demoHistory() {
  final now = DateTime.now();
  return [
    HistoryEntry(
      machineId: 'm-thinkbook',
      machineName: 'ThinkPad-X1',
      agent: 'claude',
      sessionId: 's1',
      displayName: 'auth-service',
      fromState: SessionState.working,
      toState: SessionState.confirm,
      message: '优化登录逻辑，修复偶现问题',
      at: now.subtract(const Duration(minutes: 2)),
    ),
    HistoryEntry(
      machineId: 'm-macbook',
      machineName: 'MacBook-Pro',
      agent: 'codex',
      sessionId: 's2',
      displayName: 'file-center',
      fromState: SessionState.idle,
      toState: SessionState.working,
      message: '实现文件上传接口',
      at: now.subtract(const Duration(minutes: 5)),
    ),
    HistoryEntry(
      machineId: 'm-macmini',
      machineName: 'Mac mini',
      agent: 'claude',
      sessionId: 's3',
      displayName: 'guide',
      fromState: SessionState.working,
      toState: SessionState.done,
      message: '更新文档说明',
      at: now.subtract(const Duration(minutes: 8)),
    ),
    HistoryEntry(
      machineId: 'm-ubuntu',
      machineName: 'Ubuntu-Server',
      agent: 'codex',
      sessionId: 's4',
      displayName: 'analytics',
      fromState: SessionState.idle,
      toState: SessionState.working,
      message: '重构数据统计模块',
      at: now.subtract(const Duration(minutes: 12)),
    ),
    HistoryEntry(
      machineId: 'm-thinkbook',
      machineName: 'ThinkPad-X1',
      agent: 'claude',
      sessionId: 's1',
      displayName: 'auth-service',
      fromState: SessionState.idle,
      toState: SessionState.working,
      message: '排查 token 并发刷新竞态',
      at: now.subtract(const Duration(minutes: 23)),
    ),
    HistoryEntry(
      machineId: 'm-macbook',
      machineName: 'MacBook-Pro',
      agent: 'opencode',
      sessionId: 's6',
      displayName: 'dashboard',
      fromState: SessionState.done,
      toState: SessionState.idle,
      message: '修复样式兼容问题',
      at: now.subtract(const Duration(minutes: 58)),
    ),
  ];
}

SessionUsageData _demoSessionUsage(SessionUsageKey key) {
  final now = DateTime.now();
  final seed = key.sessionId.codeUnits.fold<int>(0, (a, b) => a + b);
  final points = <SessionUsagePoint>[];
  var totalIn = 0;
  var totalOut = 0;
  var totalCache = 0;
  var totalEvents = 0;
  for (var i = 7; i >= 0; i--) {
    final t = now.subtract(Duration(minutes: i * 5));
    final inp = 4500 + ((seed + i * 7) % 9) * 1600;
    final out = 1100 + ((seed + i * 5) % 6) * 420;
    final cache = 38000 + ((seed + i * 11) % 8) * 14000;
    final real = inp + out + cache;
    totalIn += inp;
    totalOut += out;
    totalCache += cache;
    totalEvents += 2 + (i % 3);
    final label =
        '${t.hour.toString().padLeft(2, '0')}:${(t.minute - t.minute % 5).toString().padLeft(2, '0')}';
    points.add(
      SessionUsagePoint(
        bucket: label,
        at: t,
        metrics: UsageMetrics(
          inputTokens: inp,
          outputTokens: out,
          cacheHitTokens: cache,
          realUsage: real,
          cacheHitRate: cache / (cache + inp),
          estimatedCostUsd: (inp * 3 + out * 15 + cache * 0.3) / 1e6,
          eventCount: 2 + (i % 3),
          priced: true,
        ),
      ),
    );
  }
  final totalReal = totalIn + totalOut + totalCache;
  final totalCost = (totalIn * 3 + totalOut * 15 + totalCache * 0.3) / 1e6;
  final modelName =
      key.agent == 'codex' ? 'gpt-5.2' : 'claude-sonnet-4-5';
  final summary = UsageMetrics(
    inputTokens: totalIn,
    outputTokens: totalOut,
    cacheHitTokens: totalCache,
    realUsage: totalReal,
    cacheHitRate: totalCache / (totalCache + totalIn),
    estimatedCostUsd: totalCost,
    eventCount: totalEvents,
    priced: true,
  );
  return SessionUsageData(
    machineId: key.machineId,
    agent: key.agent,
    sessionId: key.sessionId,
    bucketMinutes: 5,
    summary: summary,
    models: [UsageBreakdownGroup(key: modelName, metrics: summary)],
    series: points,
  );
}

DeviceUsageSummary _demoDeviceUsage(
  String machineId,
  DateTime dayStart,
  DateTime weekStart,
  DateTime now,
) {
  final seed = machineId.codeUnits.fold<int>(0, (a, b) => a + b);
  final days = <UsageBreakdownGroup>[];
  for (var i = 0; i < 7; i++) {
    final d = weekStart.add(Duration(days: i));
    final key =
        '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    final real = 1800000 + ((seed + i * 19) % 7) * 950000;
    days.add(
      UsageBreakdownGroup(
        key: key,
        metrics: UsageMetrics(
          inputTokens: real ~/ 18,
          outputTokens: real ~/ 85,
          cacheHitTokens: (real * 0.93).round(),
          realUsage: real,
          cacheHitRate: 0.94,
          estimatedCostUsd: real / 1e6 * 0.42,
          eventCount: 24 + i * 5,
          priced: true,
        ),
      ),
    );
  }
  return DeviceUsageSummary(
    today: UsageSummary(
      from: dayStart,
      to: now,
      metrics: days.last.metrics,
    ),
    weekTrend: UsageBreakdown(
      from: weekStart,
      to: now,
      groupBy: 'day',
      groups: days,
    ),
    byAgent: UsageBreakdown(
      from: weekStart,
      to: now,
      groupBy: 'agent',
      groups: const [
        UsageBreakdownGroup(
          key: 'claude',
          metrics: UsageMetrics(
            inputTokens: 980000,
            outputTokens: 120000,
            cacheHitTokens: 19200000,
            realUsage: 20300000,
            cacheHitRate: 0.951,
            estimatedCostUsd: 6.4,
            eventCount: 165,
            priced: true,
          ),
        ),
        UsageBreakdownGroup(
          key: 'codex',
          metrics: UsageMetrics(
            inputTokens: 540000,
            outputTokens: 76000,
            cacheHitTokens: 9400000,
            realUsage: 10016000,
            cacheHitRate: 0.945,
            estimatedCostUsd: 3.1,
            eventCount: 92,
            priced: true,
          ),
        ),
        UsageBreakdownGroup(
          key: 'pi',
          metrics: UsageMetrics(
            inputTokens: 160000,
            outputTokens: 28000,
            cacheHitTokens: 2100000,
            realUsage: 2288000,
            cacheHitRate: 0.929,
            estimatedCostUsd: 0.52,
            eventCount: 38,
            priced: true,
          ),
        ),
      ],
    ),
  );
}
