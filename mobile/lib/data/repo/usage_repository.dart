import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models.dart';
import '../api/rest_client.dart';
import '../prefs/settings_store.dart';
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

  List<DateTime> trendSlots([DateTime? now]) {
    final n = now ?? DateTime.now();
    if (trendByHour) {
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

  bool get trendByHour {
    final (from, to) = window();
    return !to.difference(from).isNegative &&
        to.difference(from) <= const Duration(hours: 24);
  }

  String get trendGroupBy => trendByHour ? 'hour' : 'day';
  String get agentTrendGroupBy => trendByHour ? 'hour_agent' : 'day_agent';

  /// 稳定的缓存维度键：避免用带毫秒的 DateTime.now() 导致缓存永远无法命中。
  String get cacheRangeKey {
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
    this.breakdown,
    this.trend,
    this.agentTrend,
    this.heatmap,
    this.availableAgents = const [],
    this.loading = false,
    this.fromCache = false,
    this.error,
  });

  final UsageQueryState query;
  final UsageSummary? summary;
  final UsageBreakdown? breakdown;
  final UsageBreakdown? trend;

  /// 按时间桶 × 代理分色堆叠数据（hour_agent / day_agent）。
  final UsageBreakdown? agentTrend;

  /// 近 16 周按日用量（活跃日历热力图）。
  final UsageBreakdown? heatmap;

  /// 当前设备近 16 周实际出现过的渠道列表（按用量降序，用于动态渠道筛选）。
  final List<String> availableAgents;
  final bool loading;
  final bool fromCache;
  final String? error;

  UsageSnapshot copyWith({
    UsageQueryState? query,
    UsageSummary? summary,
    UsageBreakdown? breakdown,
    UsageBreakdown? trend,
    UsageBreakdown? agentTrend,
    UsageBreakdown? heatmap,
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
      breakdown: clearData ? null : (breakdown ?? this.breakdown),
      trend: clearData ? null : (trend ?? this.trend),
      agentTrend: clearData ? null : (agentTrend ?? this.agentTrend),
      heatmap: clearData ? null : (heatmap ?? this.heatmap),
      availableAgents:
          clearData ? const [] : (availableAgents ?? this.availableAgents),
      loading: loading ?? this.loading,
      fromCache: fromCache ?? this.fromCache,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

class UsageRepository extends StateNotifier<UsageSnapshot> {
  UsageRepository(this._ref) : super(const UsageSnapshot());

  final Ref _ref;
  int _reqSeq = 0;

  static const _freshCacheWindow = Duration(seconds: 45);
  static const _auxReuseWindow = Duration(minutes: 5);

  String? _lastRangeScope;
  String? _lastHeatmapScope;
  DateTime? _heatmapLoadedAt;
  String? _lastAgentsScope;
  DateTime? _agentsLoadedAt;

  AppSettings get _settings => _ref.read(settingsProvider);

  UsageDiskCache get _cache =>
      UsageDiskCache(_ref.read(sharedPrefsProvider));

  Future<void> setQuery(UsageQueryState query) async {
    state = state.copyWith(query: query);
    await refresh();
  }

  Future<void> refresh({bool forceNetwork = false}) async {
    final s = _settings;
    if (!s.isConfigured) {
      state = UsageSnapshot(query: state.query);
      return;
    }

    final seq = ++_reqSeq;
    final q = state.query;
    final (from, to) = q.window();
    final (trendFrom, trendTo) = q.trendWindow();
    final baseUrl = s.baseUrl.trim();
    final rangeScope =
        '$baseUrl|${q.cacheRangeKey}|${q.machineId ?? ''}|${q.agent ?? ''}|${q.trendGroupBy}';
    final heatmapScope = '$baseUrl|${q.machineId ?? ''}|${q.agent ?? ''}';
    final agentsScope = '$baseUrl|${q.machineId ?? ''}';

    final cacheKey = _cache.key(
      baseUrl: baseUrl,
      from: q.cacheRangeKey,
      to: '',
      machineId: q.machineId,
      agent: q.agent,
      groupBy: '${q.groupBy}|${q.trendGroupBy}',
    );

    CachedUsage? cached;
    if (!forceNetwork && !s.demoMode) {
      cached = _cache.read(cacheKey);
      if (cached != null) {
        final age = DateTime.now().difference(cached.savedAt);
        state = state.copyWith(
          loading: false,
          fromCache: true,
          summary: cached.summary,
          breakdown: cached.breakdown,
          trend: cached.trend,
          agentTrend: cached.agentTrend,
          heatmap: cached.heatmap ?? state.heatmap,
          availableAgents: cached.availableAgents.isNotEmpty
              ? cached.availableAgents
              : state.availableAgents,
          clearError: true,
        );
        _lastRangeScope = rangeScope;
        if (cached.heatmap != null) {
          _lastHeatmapScope = heatmapScope;
          _heatmapLoadedAt = cached.savedAt;
        }
        if (cached.availableAgents.isNotEmpty) {
          _lastAgentsScope = agentsScope;
          _agentsLoadedAt = cached.savedAt;
        }
        // 45 秒内命中的热缓存直接秒开，不再重复打后端；手动刷新会传 forceNetwork=true。
        if (age <= _freshCacheWindow) {
          return;
        }
      } else {
        state = state.copyWith(loading: true, clearError: true);
      }
    } else {
      state = state.copyWith(loading: true, clearError: true);
    }

    if (s.demoMode) {
      await Future<void>.delayed(const Duration(milliseconds: 40));
      if (seq != _reqSeq) return;
      state = state.copyWith(
        loading: false,
        fromCache: false,
        summary: _demoSummary(from, to),
        breakdown: _demoBreakdown(from, to, q.groupBy),
        trend: _demoTrend(trendFrom, trendTo, byHour: q.trendByHour),
        agentTrend: _demoAgentTrend(trendFrom, trendTo, byHour: q.trendByHour),
        heatmap: _demoHeatmap(),
        availableAgents: const ['claude', 'codex', 'opencode', 'gemini', 'dsh', 'pi'],
        clearError: true,
      );
      return;
    }

    try {
      final client = RestClient(baseUrl: s.baseUrl, apiKey: s.apiKey);
      final n = DateTime.now();

      // 情况 1：仅切换了排行维度（模型/渠道/设备/项目/会话），其余数据直接复用，只发 1 个接口！
      final onlyBreakdownChanged = !forceNetwork &&
          _lastRangeScope == rangeScope &&
          state.summary != null &&
          state.trend != null;
      if (onlyBreakdownChanged) {
        final breakdown = await client.fetchUsageBreakdown(
          from: from,
          to: to,
          groupBy: q.groupBy,
          machineId: q.machineId,
          agent: q.agent,
        );
        if (seq != _reqSeq) return;
        state = state.copyWith(
          loading: false,
          fromCache: false,
          breakdown: breakdown,
          clearError: true,
        );
        await _cache.write(
          cacheKey,
          CachedUsage(
            savedAt: DateTime.now(),
            summary: state.summary!,
            breakdown: breakdown,
            trend: state.trend!,
            agentTrend: state.agentTrend,
            heatmap: state.heatmap,
            availableAgents: state.availableAgents,
          ),
        );
        return;
      }

      // 情况 2：按需并发请求，24 周热力图与渠道列表在同范围 5 分钟内直接复用，不再无差别重查。
      final reuseHeatmap = !forceNetwork &&
          _lastHeatmapScope == heatmapScope &&
          state.heatmap != null &&
          _heatmapLoadedAt != null &&
          n.difference(_heatmapLoadedAt!) <= _auxReuseWindow;
      final reuseAgents = !forceNetwork &&
          _lastAgentsScope == agentsScope &&
          state.availableAgents.isNotEmpty &&
          _agentsLoadedAt != null &&
          n.difference(_agentsLoadedAt!) <= _auxReuseWindow;

      final heatTo = n;
      final today = DateTime(n.year, n.month, n.day);
      final thisWeekMonday =
          today.subtract(Duration(days: today.weekday - 1));
      final heatFrom = thisWeekMonday.subtract(const Duration(days: 23 * 7));

      final results = await Future.wait<Object?>([
        client.fetchUsageSummary(
          from: from,
          to: to,
          machineId: q.machineId,
          agent: q.agent,
        ),
        client.fetchUsageBreakdown(
          from: from,
          to: to,
          groupBy: q.groupBy,
          machineId: q.machineId,
          agent: q.agent,
        ),
        client.fetchUsageBreakdown(
          from: trendFrom,
          to: trendTo,
          groupBy: q.trendGroupBy,
          machineId: q.machineId,
          agent: q.agent,
        ),
        reuseHeatmap
            ? Future<Object?>.value(state.heatmap)
            : client.fetchUsageBreakdown(
                from: heatFrom,
                to: heatTo,
                groupBy: 'day',
                machineId: q.machineId,
                agent: q.agent,
              ),
        client
            .fetchUsageBreakdown(
              from: trendFrom,
              to: trendTo,
              groupBy: q.agentTrendGroupBy,
              machineId: q.machineId,
              agent: q.agent,
            )
            .catchError((_) => UsageBreakdown(
                  from: trendFrom,
                  to: trendTo,
                  groupBy: q.agentTrendGroupBy,
                  groups: const [],
                )),
        // 不带 agent 过滤拉取全量出现过的渠道，保证选定单渠道后仍可切回其他渠道。
        reuseAgents
            ? Future<Object?>.value(null)
            : client
                .fetchUsageBreakdown(
                  from: heatFrom,
                  to: heatTo,
                  groupBy: 'agent',
                  machineId: q.machineId,
                )
                .catchError((_) => UsageBreakdown(
                      from: heatFrom,
                      to: heatTo,
                      groupBy: 'agent',
                      groups: const [],
                    )),
      ]);
      if (seq != _reqSeq) return;
      final summary = results[0]! as UsageSummary;
      final breakdown = results[1]! as UsageBreakdown;
      final trend = results[2]! as UsageBreakdown;
      final heatmap = results[3] as UsageBreakdown?;
      final agentTrend = results[4] as UsageBreakdown?;
      final agentListBd = results[5] as UsageBreakdown?;
      final reportedAgents = <String>[
        for (final g in agentListBd?.groups ?? const <UsageBreakdownGroup>[])
          if (g.key.trim().isNotEmpty) g.key.trim().toLowerCase(),
      ];
      final availableAgents = reportedAgents.isNotEmpty
          ? reportedAgents
          : state.availableAgents;
      final nowDone = DateTime.now();
      _lastRangeScope = rangeScope;
      if (!reuseHeatmap && heatmap != null) {
        _lastHeatmapScope = heatmapScope;
        _heatmapLoadedAt = nowDone;
      }
      if (!reuseAgents && availableAgents.isNotEmpty) {
        _lastAgentsScope = agentsScope;
        _agentsLoadedAt = nowDone;
      }
      state = state.copyWith(
        loading: false,
        fromCache: false,
        summary: summary,
        breakdown: breakdown,
        trend: trend,
        agentTrend: agentTrend,
        heatmap: heatmap,
        availableAgents: availableAgents,
        clearError: true,
      );
      await _cache.write(
        cacheKey,
        CachedUsage(
          savedAt: nowDone,
          summary: summary,
          breakdown: breakdown,
          trend: trend,
          agentTrend: agentTrend,
          heatmap: heatmap,
          availableAgents: availableAgents,
        ),
      );
    } catch (e) {
      if (seq != _reqSeq) return;
      state = state.copyWith(
        loading: false,
        error: state.summary == null ? e.toString() : null,
      );
    }
  }
}

/// 首页总览专用的今日汇总、今日按小时趋势、26 渠道分布与近期高消耗历史会话。
class TodayOverviewUsage {
  const TodayOverviewUsage({
    required this.summary,
    required this.hourlyTrend,
    required this.hourlyByAgent,
    this.byAgent,
    this.topSessions = const [],
  });

  final UsageSummary summary;
  final UsageBreakdown hourlyTrend;
  final UsageBreakdown hourlyByAgent;
  final UsageBreakdown? byAgent;
  final List<SessionHistoryItem> topSessions;
}

final todayOverviewUsageProvider =
    FutureProvider<TodayOverviewUsage?>((ref) async {
  final s = ref.watch(settingsProvider);
  if (!s.isConfigured) return null;
  final now = DateTime.now();
  final from = DateTime(now.year, now.month, now.day);
  final weekFrom = now.subtract(const Duration(days: 7));
  if (s.demoMode) {
    final demoTop = demoSessionHistoryPage(
      const SessionHistoryQueryState(sort: 'real_usage'),
    ).items.take(6).toList();
    return TodayOverviewUsage(
      summary: _demoSummary(from, now),
      hourlyTrend: _demoTrend(from, now, byHour: true),
      hourlyByAgent: _demoAgentTrend(from, now, byHour: true),
      byAgent: _demoBreakdown(from, now, 'agent'),
      topSessions: demoTop,
    );
  }
  final client = RestClient(baseUrl: s.baseUrl, apiKey: s.apiKey);
  try {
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
      client
          .fetchSessionHistory(
            from: weekFrom,
            to: now,
            sort: 'real_usage',
            rollupSubagents: true,
            limit: 6,
            offset: 0,
          )
          .catchError((_) => const SessionHistoryPage()),
    ]);
    final topPage = results[4] as SessionHistoryPage?;
    return TodayOverviewUsage(
      summary: results[0]! as UsageSummary,
      hourlyTrend: results[1]! as UsageBreakdown,
      hourlyByAgent: results[2]! as UsageBreakdown,
      byAgent: results[3] as UsageBreakdown?,
      topSessions: topPage?.items ?? const [],
    );
  } catch (_) {
    return null;
  }
});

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
  ref.listen<List<Machine>>(
    statusRepositoryProvider.select((s) => s.machines),
    (_, __) {},
  );
  return repo;
});
