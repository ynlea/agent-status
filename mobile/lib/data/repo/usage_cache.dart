import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/models.dart';

String _encodeUsageCachePayload(Map<String, dynamic> payload) =>
    jsonEncode(payload);

/// Disk cache for usage API payloads (per query fingerprint).
class UsageDiskCache {
  UsageDiskCache(this._prefs);

  final SharedPreferences _prefs;
  static const _prefix = 'usage_cache_v4:';
  static const ttl = Duration(minutes: 10);

  String key({
    required String baseUrl,
    String mode = 'online',
    required String from,
    required String to,
    String? machineId,
    String? agent,
    required String groupBy,
  }) {
    return '$_prefix$mode|$baseUrl|$machineId|$agent|$from|$to|$groupBy';
  }

  CachedUsage? read(String key) {
    final raw = _prefs.getString(key);
    if (raw == null || raw.isEmpty) return null;
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final savedAt = DateTime.tryParse('${map['saved_at']}');
      if (savedAt == null) return null;
      if (DateTime.now().difference(savedAt) > ttl) return null;
      final heatRaw = map['heatmap'];
      final rhythmRaw = map['rhythm_hourly'];
      final agentTrendRaw = map['agent_trend'];
      final prevSummaryRaw = map['previous_summary'];
      final prevBreakdownRaw = map['previous_breakdown'];
      final modelRaw = map['model_breakdown'];
      final agentRaw = map['agent_breakdown'];
      final projectRaw = map['project_breakdown'];
      final machineRaw = map['machine_breakdown'];
      final agentsRaw = map['available_agents'];
      final availableAgents = agentsRaw is List
          ? agentsRaw
              .map((e) => '$e'.trim().toLowerCase())
              .where((e) => e.isNotEmpty)
              .toList()
          : const <String>[];
      UsageBreakdown? parseBd(Object? v) =>
          v is Map ? UsageBreakdown.fromJson(v.cast<String, dynamic>()) : null;
      return CachedUsage(
        savedAt: savedAt,
        summary: UsageSummary.fromJson(
          (map['summary'] as Map).cast<String, dynamic>(),
        ),
        previousSummary: prevSummaryRaw is Map
            ? UsageSummary.fromJson(prevSummaryRaw.cast<String, dynamic>())
            : null,
        breakdown: UsageBreakdown.fromJson(
          (map['breakdown'] as Map).cast<String, dynamic>(),
        ),
        previousBreakdown: parseBd(prevBreakdownRaw),
        modelBreakdown: parseBd(modelRaw),
        agentBreakdown: parseBd(agentRaw),
        projectBreakdown: parseBd(projectRaw),
        machineBreakdown: parseBd(machineRaw),
        trend: UsageBreakdown.fromJson(
          (map['trend'] as Map).cast<String, dynamic>(),
        ),
        agentTrend: parseBd(agentTrendRaw),
        heatmap: parseBd(heatRaw),
        rhythmHourly: parseBd(rhythmRaw),
        availableAgents: availableAgents,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> write(String key, CachedUsage data) async {
    final payload = {
      'saved_at': data.savedAt.toIso8601String(),
      'summary': _summaryJson(data.summary),
      if (data.previousSummary != null)
        'previous_summary': _summaryJson(data.previousSummary!),
      'breakdown': _breakdownJson(data.breakdown),
      if (data.previousBreakdown != null)
        'previous_breakdown': _breakdownJson(data.previousBreakdown!),
      if (data.modelBreakdown != null)
        'model_breakdown': _breakdownJson(data.modelBreakdown!),
      if (data.agentBreakdown != null)
        'agent_breakdown': _breakdownJson(data.agentBreakdown!),
      if (data.projectBreakdown != null)
        'project_breakdown': _breakdownJson(data.projectBreakdown!),
      if (data.machineBreakdown != null)
        'machine_breakdown': _breakdownJson(data.machineBreakdown!),
      'trend': _breakdownJson(data.trend),
      if (data.agentTrend != null)
        'agent_trend': _breakdownJson(data.agentTrend!),
      if (data.heatmap != null) 'heatmap': _breakdownJson(data.heatmap!),
      if (data.rhythmHourly != null)
        'rhythm_hourly': _breakdownJson(data.rhythmHourly!),
      if (data.availableAgents.isNotEmpty)
        'available_agents': data.availableAgents,
    };
    final totalGroups = data.breakdown.groups.length +
        data.trend.groups.length +
        (data.heatmap?.groups.length ?? 0) +
        (data.rhythmHourly?.groups.length ?? 0);
    final encoded = (!kIsWeb && totalGroups >= 60)
        ? await compute(_encodeUsageCachePayload, payload)
        : jsonEncode(payload);
    await _prefs.setString(key, encoded);
  }

  /// 清除全部用量磁盘缓存，确保设备删除后不会残留旧统计数据。
  Future<void> clearAll() async {
    final keys = _prefs.getKeys().where((k) => k.startsWith(_prefix)).toList();
    for (final k in keys) {
      await _prefs.remove(k);
    }
  }

  Map<String, dynamic> _summaryJson(UsageSummary s) => {
        'from': s.from?.toIso8601String(),
        'to': s.to?.toIso8601String(),
        ..._metricsJson(s.metrics),
      };

  Map<String, dynamic> _breakdownJson(UsageBreakdown b) => {
        'from': b.from?.toIso8601String(),
        'to': b.to?.toIso8601String(),
        'group_by': b.groupBy,
        'groups': b.groups
            .map((g) => {
                  'key': g.key,
                  ..._metricsJson(g.metrics),
                  if (g.sessionMeta != null)
                    'session_meta': g.sessionMeta!.toJson(),
                })
            .toList(),
      };

  Map<String, dynamic> _metricsJson(UsageMetrics m) => {
        'input_tokens': m.inputTokens,
        'output_tokens': m.outputTokens,
        'reasoning_tokens': m.reasoningTokens,
        'cache_write_tokens': m.cacheWriteTokens,
        'cache_hit_tokens': m.cacheHitTokens,
        'real_usage': m.realUsage,
        'cache_hit_rate': m.cacheHitRate,
        'estimated_cost_usd': m.estimatedCostUsd,
        'cache_saved_usd': m.cacheSavedUsd,
        'event_count': m.eventCount,
        'priced': m.priced,
        'avg_ttft_ms': m.avgTtftMs,
        'p50_ttft_ms': m.p50TtftMs,
        'p90_ttft_ms': m.p90TtftMs,
        'ttft_count': m.ttftCount,
        'avg_tps': m.avgTps,
        'peak_tps': m.peakTps,
        'tps_mode': m.tpsMode,
        'tps_count': m.tpsCount,
        'total_duration_ms': m.totalDurationMs,
      };
}

class CachedUsage {
  const CachedUsage({
    required this.savedAt,
    required this.summary,
    this.previousSummary,
    required this.breakdown,
    this.previousBreakdown,
    this.modelBreakdown,
    this.agentBreakdown,
    this.projectBreakdown,
    this.machineBreakdown,
    required this.trend,
    this.agentTrend,
    this.heatmap,
    this.rhythmHourly,
    this.availableAgents = const [],
  });

  final DateTime savedAt;
  final UsageSummary summary;
  final UsageSummary? previousSummary;
  final UsageBreakdown breakdown;
  final UsageBreakdown? previousBreakdown;
  final UsageBreakdown? modelBreakdown;
  final UsageBreakdown? agentBreakdown;
  final UsageBreakdown? projectBreakdown;
  final UsageBreakdown? machineBreakdown;
  final UsageBreakdown trend;
  final UsageBreakdown? agentTrend;
  final UsageBreakdown? heatmap;
  final UsageBreakdown? rhythmHourly;
  final List<String> availableAgents;

  bool get isComplete =>
      modelBreakdown != null &&
      agentBreakdown != null &&
      projectBreakdown != null &&
      machineBreakdown != null &&
      rhythmHourly != null;

  bool get isFresh => DateTime.now().difference(savedAt) <= UsageDiskCache.ttl;
}
