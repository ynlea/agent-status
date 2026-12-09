import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../api/rest_client.dart';
import '../prefs/active_connection.dart';
import 'session_history_repository.dart';

/// 单次洞察抽屉查询参数（值相等，用作 Riverpod family 键）。
@immutable
class UsageInsightRequest {
  const UsageInsightRequest({
    required this.kind,
    this.key = '',
    this.moverDim,
    this.weekday,
    this.hour,
    this.from,
    this.to,
    this.prevFrom,
    this.prevTo,
    this.machineId,
    this.agent,
  });

  /// model | agent | project | machine | day | rhythm | mover
  final String kind;
  final String key;
  final String? moverDim;
  final int? weekday; // 0..6 (Mon..Sun), null = all
  final int? hour; // 0..23, null = all
  final DateTime? from;
  final DateTime? to;
  final DateTime? prevFrom;
  final DateTime? prevTo;
  final String? machineId;
  final String? agent;

  UsageInsightRequest copyWith({
    String? kind,
    String? key,
    String? moverDim,
    int? weekday,
    int? hour,
    DateTime? from,
    DateTime? to,
    DateTime? prevFrom,
    DateTime? prevTo,
    String? machineId,
    String? agent,
  }) {
    return UsageInsightRequest(
      kind: kind ?? this.kind,
      key: key ?? this.key,
      moverDim: moverDim ?? this.moverDim,
      weekday: weekday ?? this.weekday,
      hour: hour ?? this.hour,
      from: from ?? this.from,
      to: to ?? this.to,
      prevFrom: prevFrom ?? this.prevFrom,
      prevTo: prevTo ?? this.prevTo,
      machineId: machineId ?? this.machineId,
      agent: agent ?? this.agent,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is UsageInsightRequest &&
        other.kind == kind &&
        other.key == key &&
        other.moverDim == moverDim &&
        other.weekday == weekday &&
        other.hour == hour &&
        other.from?.millisecondsSinceEpoch == from?.millisecondsSinceEpoch &&
        other.to?.millisecondsSinceEpoch == to?.millisecondsSinceEpoch &&
        other.prevFrom?.millisecondsSinceEpoch ==
            prevFrom?.millisecondsSinceEpoch &&
        other.prevTo?.millisecondsSinceEpoch ==
            prevTo?.millisecondsSinceEpoch &&
        other.machineId == machineId &&
        other.agent == agent;
  }

  @override
  int get hashCode => Object.hash(
        kind,
        key,
        moverDim,
        weekday,
        hour,
        from?.millisecondsSinceEpoch,
        to?.millisecondsSinceEpoch,
        prevFrom?.millisecondsSinceEpoch,
        prevTo?.millisecondsSinceEpoch,
        machineId,
        agent,
      );
}

final usageInsightProvider = FutureProvider.autoDispose
    .family<UsageInsightData, UsageInsightRequest>((ref, req) async {
  final conn = ref.watch(activeConnectionProvider);
  if (conn.demoMode) {
    return buildDemoUsageInsight(req);
  }
  if (!conn.canRequestApi) {
    throw StateError(conn.isLocalMode ? '本地服务尚未就绪' : '尚未配置服务端连接信息');
  }
  final client = RestClient(
    baseUrl: conn.baseUrl,
    apiKey: conn.apiKey,
  );
  return client.fetchUsageInsight(
    kind: req.kind,
    key: req.key,
    moverDim: req.moverDim,
    weekday: req.weekday,
    hour: req.hour,
    from: req.from,
    to: req.to,
    prevFrom: req.prevFrom,
    prevTo: req.prevTo,
    machineId: req.machineId,
    agent: req.agent,
  );
});

const List<ModelPriceInfo> _demoModelCatalog = [
  ModelPriceInfo(
    modelId: 'claude-opus-4-6',
    displayName: 'Claude Opus 4.6',
    provider: 'anthropic',
    inputPerM: 5,
    outputPerM: 25,
    cacheReadPerM: 0.50,
    cacheWritePerM: 6.25,
    cacheWrite1hPerM: 10,
    longContextThreshold: 200000,
    inputAbovePerM: 10,
    outputAbovePerM: 37.5,
    cacheReadAbovePerM: 1.0,
    cacheWriteAbovePerM: 12.5,
    contextWindow: 1000000,
    maxOutputTokens: 128000,
    releasedAt: '2026-02-05',
    capabilities: ['reasoning', 'vision', 'tools', 'caching'],
    source: 'override',
  ),
  ModelPriceInfo(
    modelId: 'claude-sonnet-4-6',
    displayName: 'Claude Sonnet 4.6',
    provider: 'anthropic',
    inputPerM: 3,
    outputPerM: 15,
    cacheReadPerM: 0.30,
    cacheWritePerM: 3.75,
    cacheWrite1hPerM: 6,
    longContextThreshold: 200000,
    inputAbovePerM: 6,
    outputAbovePerM: 22.5,
    cacheReadAbovePerM: 0.60,
    cacheWriteAbovePerM: 7.50,
    contextWindow: 1000000,
    maxOutputTokens: 64000,
    releasedAt: '2026-02-17',
    capabilities: ['reasoning', 'vision', 'tools', 'caching'],
    source: 'override',
  ),
  ModelPriceInfo(
    modelId: 'claude-haiku-4-5',
    displayName: 'Claude Haiku 4.5',
    provider: 'anthropic',
    inputPerM: 1,
    outputPerM: 5,
    cacheReadPerM: 0.10,
    cacheWritePerM: 1.25,
    cacheWrite1hPerM: 2,
    contextWindow: 200000,
    maxOutputTokens: 64000,
    releasedAt: '2025-10-15',
    capabilities: ['reasoning', 'vision', 'tools', 'caching'],
    source: 'override',
  ),
  ModelPriceInfo(
    modelId: 'gpt-5-4',
    displayName: 'GPT-5.4',
    provider: 'openai',
    inputPerM: 2.50,
    outputPerM: 15,
    cacheReadPerM: 0.25,
    contextWindow: 1050000,
    maxOutputTokens: 128000,
    releasedAt: '2026-03-05',
    capabilities: ['reasoning', 'vision', 'tools', 'caching'],
    source: 'bundled',
  ),
  ModelPriceInfo(
    modelId: 'gemini-2-5-pro',
    displayName: 'Gemini 2.5 Pro',
    provider: 'google',
    inputPerM: 1.25,
    outputPerM: 10,
    cacheReadPerM: 0.125,
    longContextThreshold: 200000,
    inputAbovePerM: 2.50,
    outputAbovePerM: 15,
    cacheReadAbovePerM: 0.25,
    contextWindow: 1048576,
    maxOutputTokens: 65536,
    releasedAt: '2025-03-25',
    capabilities: ['reasoning', 'vision', 'tools', 'caching'],
    source: 'litellm',
  ),
  ModelPriceInfo(
    modelId: 'deepseek-reasoner',
    displayName: 'DeepSeek Reasoner',
    provider: 'deepseek',
    inputPerM: 0.28,
    outputPerM: 0.42,
    cacheReadPerM: 0.028,
    contextWindow: 128000,
    maxOutputTokens: 64000,
    releasedAt: '2025-01-20',
    capabilities: ['reasoning', 'tools', 'caching'],
    source: 'litellm',
  ),
  ModelPriceInfo(
    modelId: 'kimi-k2-5',
    displayName: 'Kimi K2.5',
    provider: 'moonshot',
    inputPerM: 0.60,
    outputPerM: 3.0,
    cacheReadPerM: 0.10,
    contextWindow: 262144,
    maxOutputTokens: 32768,
    releasedAt: '2026-01-27',
    capabilities: ['reasoning', 'vision', 'tools', 'caching'],
    source: 'openrouter',
  ),
];

/// 演示模式下生成完整的洞察抽屉样例数据，确保离线体验和组件测试覆盖全部 7 类视图。
UsageInsightData buildDemoUsageInsight(UsageInsightRequest req) {
  final now = DateTime.now();
  final from = req.from ?? now.subtract(const Duration(days: 7));
  final to = req.to ?? now;
  final seed = req.key.hashCode.abs() + (req.weekday ?? 0) * 17 + (req.hour ?? 0) * 31;
  final factor = 0.7 + (seed % 7) * 0.12;

  UsageMetrics mkMetrics(double scale, {int ttft = 820, double tps = 58.4, double hit = 0.78}) {
    final inTok = (180000 * scale).round();
    final outTok = (62000 * scale).round();
    final reasonTok = (14000 * scale).round();
    final cw = (95000 * scale).round();
    final ch = ((inTok + cw) * hit / math.max(0.08, 1 - hit)).round();
    final real = inTok + outTok + cw + ch;
    final cost = double.parse((2.45 * scale).toStringAsFixed(3));
    final saved = double.parse((1.65 * scale).toStringAsFixed(3));
    return UsageMetrics(
      inputTokens: inTok,
      outputTokens: outTok,
      reasoningTokens: reasonTok,
      cacheWriteTokens: cw,
      cacheHitTokens: ch,
      realUsage: real,
      cacheHitRate: hit,
      estimatedCostUsd: cost,
      cacheSavedUsd: saved,
      eventCount: math.max(1, (28 * scale).round()),
      priced: true,
      avgTtftMs: ttft,
      p50TtftMs: (ttft * 0.88).round(),
      p90TtftMs: (ttft * 1.45).round(),
      ttftCount: math.max(1, (24 * scale).round()),
      avgTps: tps,
      peakTps: double.parse((tps * 1.38).toStringAsFixed(1)),
      tpsMode: 'stream',
      tpsCount: math.max(1, (24 * scale).round()),
      totalDurationMs: (95000 * scale).round(),
    );
  }

  final summary = mkMetrics(factor);
  final baseline = mkMetrics(
    req.kind == 'mover' ? factor * 0.68 : factor * 3.1,
    ttft: 940,
    tps: 52.1,
    hit: 0.72,
  );

  final trendByHour = req.kind == 'day' || to.difference(from) <= const Duration(hours: 48);
  final trend = <UsageBreakdownGroup>[];
  final prevTrend = <UsageBreakdownGroup>[];
  if (trendByHour) {
    final prevAnchor = req.prevTo ?? to.subtract(const Duration(days: 1));
    final prevDay =
        '${prevAnchor.year.toString().padLeft(4, '0')}-${prevAnchor.month.toString().padLeft(2, '0')}-${prevAnchor.day.toString().padLeft(2, '0')}';
    for (var h = 0; h < 24; h++) {
      final wave = (h >= 9 && h <= 23) ? (0.4 + ((h + seed) % 5) * 0.25) : 0.08;
      final d = req.kind == 'day' && req.key.length == 10
          ? req.key
          : '${to.year.toString().padLeft(4, '0')}-${to.month.toString().padLeft(2, '0')}-${to.day.toString().padLeft(2, '0')}';
      final hh = h.toString().padLeft(2, '0');
      trend.add(UsageBreakdownGroup(key: '${d}T$hh', metrics: mkMetrics(wave * 0.14, ttft: 760 + (h % 4) * 90)));
      prevTrend.add(UsageBreakdownGroup(key: '${prevDay}T$hh', metrics: mkMetrics(wave * 0.095)));
    }
  } else {
    final days = to.difference(from).inDays.clamp(3, 14);
    final prevAnchor = req.prevTo ?? to.subtract(Duration(days: days));
    for (var i = days - 1; i >= 0; i--) {
      final d = to.subtract(Duration(days: i));
      final pd = prevAnchor.subtract(Duration(days: i));
      final key =
          '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
      final prevKey =
          '${pd.year.toString().padLeft(4, '0')}-${pd.month.toString().padLeft(2, '0')}-${pd.day.toString().padLeft(2, '0')}';
      final w = 0.55 + ((i * 3 + seed) % 5) * 0.22;
      trend.add(UsageBreakdownGroup(key: key, metrics: mkMetrics(w * 0.28)));
      prevTrend.add(UsageBreakdownGroup(key: prevKey, metrics: mkMetrics(w * 0.19)));
    }
  }

  final hourProfile = [
    for (var h = 0; h < 24; h++)
      UsageBreakdownGroup(
        key: h.toString().padLeft(2, '0'),
        metrics: mkMetrics((h >= 9 && h <= 23) ? (0.12 + ((h * 7 + seed) % 6) * 0.07) : 0.02),
      ),
  ];
  final weekdayProfile = [
    for (var d = 0; d < 7; d++)
      UsageBreakdownGroup(
        key: '$d',
        metrics: mkMetrics(d < 5 ? (0.45 + ((d + seed) % 3) * 0.18) : 0.22),
      ),
  ];

  final demoSessions = demoSessionHistoryPage(const SessionHistoryQueryState()).items.take(3).toList();
  final byAgent = [
    UsageBreakdownGroup(key: 'claude', metrics: mkMetrics(factor * 0.58)),
    UsageBreakdownGroup(key: 'codex', metrics: mkMetrics(factor * 0.27)),
    UsageBreakdownGroup(key: 'antigravity', metrics: mkMetrics(factor * 0.15)),
  ];
  final byModel = [
    UsageBreakdownGroup(key: 'claude-sonnet-4-6', metrics: mkMetrics(factor * 0.52)),
    UsageBreakdownGroup(key: 'claude-opus-4-6', metrics: mkMetrics(factor * 0.28)),
    UsageBreakdownGroup(key: 'gpt-5-4', metrics: mkMetrics(factor * 0.20)),
  ];
  final byProject = [
    UsageBreakdownGroup(key: 'ThinkPad-X1\x1f/work/agent-status', metrics: mkMetrics(factor * 0.54)),
    UsageBreakdownGroup(key: 'ThinkPad-X1\x1f/work/billing-core', metrics: mkMetrics(factor * 0.29)),
    UsageBreakdownGroup(key: 'MacStudio\x1f/work/design-kit', metrics: mkMetrics(factor * 0.17)),
  ];

  ModelPriceInfo? matchedModel;
  final targetKey = req.key.toLowerCase();
  for (final m in _demoModelCatalog) {
    if (targetKey.contains(m.modelId) || m.modelId.contains(targetKey.replaceAll('.', '-'))) {
      matchedModel = m;
      break;
    }
  }
  matchedModel ??= _demoModelCatalog[1];

  final isModelRelated = req.kind == 'model' || (req.kind == 'mover' && req.moverDim == 'model');
  final promptTiers = [
    UsagePromptTierStat(
      tier: 0,
      label: '常规上下文',
      eventCount: (summary.eventCount * 0.82).round(),
      realUsage: (summary.realUsage * 0.74).round(),
      inputTokens: (summary.inputTokens * 0.72).round(),
      outputTokens: (summary.outputTokens * 0.80).round(),
      reasoningTokens: (summary.reasoningTokens * 0.78).round(),
      cacheWriteTokens: (summary.cacheWriteTokens * 0.74).round(),
      cacheHitTokens: (summary.cacheHitTokens * 0.75).round(),
      estimatedCostUsd: (summary.estimatedCostUsd ?? 0) * 0.65,
    ),
    UsagePromptTierStat(
      tier: 2,
      label: '>200k 阶梯',
      eventCount: math.max(1, (summary.eventCount * 0.18).round()),
      realUsage: (summary.realUsage * 0.26).round(),
      inputTokens: (summary.inputTokens * 0.28).round(),
      outputTokens: (summary.outputTokens * 0.20).round(),
      reasoningTokens: (summary.reasoningTokens * 0.22).round(),
      cacheWriteTokens: (summary.cacheWriteTokens * 0.26).round(),
      cacheHitTokens: (summary.cacheHitTokens * 0.25).round(),
      estimatedCostUsd: (summary.estimatedCostUsd ?? 0) * 0.35,
    ),
  ];

  const wdNames = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
  var title = req.key;
  var subtitle = '';
  if (req.kind == 'model') {
    title = matchedModel.title;
    subtitle = req.key;
  } else if (req.kind == 'agent') {
    title = agentDisplayName(req.key);
  } else if (req.kind == 'project') {
    final parts = req.key.split('\x1f');
    final rawPath = parts.length > 1 ? parts[1] : req.key;
    final segs = rawPath.replaceAll('\\', '/').split('/').where((e) => e.isNotEmpty).toList();
    title = segs.isEmpty ? rawPath : segs.last;
    subtitle = parts.length > 1 ? parts.first : '';
  } else if (req.kind == 'day') {
    title = req.key;
    subtitle = '单日工作日报';
  } else if (req.kind == 'rhythm') {
    if (req.weekday != null && req.hour != null) {
      title = '${wdNames[req.weekday!.clamp(0, 6)]} ${req.hour!.toString().padLeft(2, '0')}:00';
      subtitle = '近 14 天该时段习惯与响应速度';
    } else if (req.weekday != null) {
      title = '每${wdNames[req.weekday!.clamp(0, 6)]} 汇总';
      subtitle = '近 14 天全天 24 小时分布';
    } else if (req.hour != null) {
      title = '每日 ${req.hour!.toString().padLeft(2, '0')}:00 汇总';
      subtitle = '近 14 天周一至周日分布';
    } else {
      title = '工作节律汇总';
    }
  }

  return UsageInsightData(
    kind: req.kind,
    key: req.key,
    title: title,
    subtitle: subtitle,
    from: from,
    to: to,
    summary: summary,
    baselineSummary: baseline,
    trendGroupBy: trendByHour ? 'hour' : 'day',
    trend: trend,
    previousTrend: req.kind == 'mover' ? prevTrend : const [],
    hourProfile: (req.kind == 'machine' || req.kind == 'day' || (req.kind == 'rhythm' && req.weekday != null && req.hour == null))
        ? hourProfile
        : const [],
    weekdayProfile: (req.kind == 'rhythm' && req.weekday == null && req.hour != null)
        ? weekdayProfile
        : const [],
    byModel: req.kind == 'model' ? const [] : byModel,
    byAgent: req.kind == 'agent' ? const [] : byAgent,
    byProject: req.kind == 'project' ? const [] : byProject,
    topSessions: demoSessions,
    modelInfo: isModelRelated ? matchedModel : null,
    compareModels: isModelRelated
        ? _demoModelCatalog.where((m) => m.modelId != matchedModel!.modelId).toList()
        : const [],
    promptTiers: (req.kind == 'model' || req.kind == 'project') ? promptTiers : const [],
    extra: UsageInsightExtra(
      machineId: req.kind == 'machine' ? 'm-thinkbook' : '',
      machineName: req.kind == 'machine' ? req.key : 'ThinkPad-X1',
      platform: 'linux',
      arch: 'amd64',
      version: '0.7.5',
      online: true,
      lastSeen: now.subtract(const Duration(seconds: 18)),
      projectPath: req.kind == 'project' ? (req.key.contains('\x1f') ? req.key.split('\x1f').last : req.key) : '',
      sessionCount: 9,
      activeDays: 5,
      avgSessionTurns: 11.4,
      avgSessionDurationSec: 420,
      subagentTokens: (summary.realUsage * 0.21).round(),
      subagentShare: 0.21,
      cacheAnomalyCount: 2,
      maxContextTokens: 248000,
      weekday: req.weekday,
      hour: req.hour,
      moverDim: req.moverDim ?? '',
      moverFactors: req.kind == 'mover'
          ? UsageMoverFactors(
              eventsCurr: summary.eventCount,
              eventsPrev: baseline.eventCount,
              eventsDeltaPct: 46.8,
              tokensPerEventCurr: summary.realUsage / math.max(1, summary.eventCount),
              tokensPerEventPrev: baseline.realUsage / math.max(1, baseline.eventCount),
              tokensPerEventDeltaPct: 12.4,
              cacheRateCurr: summary.cacheHitRate,
              cacheRatePrev: baseline.cacheHitRate,
              cacheRateDeltaPP: 6.0,
              costCurr: summary.estimatedCostUsd,
              costPrev: baseline.estimatedCostUsd,
              costDeltaUsd: (summary.estimatedCostUsd ?? 0) - (baseline.estimatedCostUsd ?? 0),
              costDeltaPct: 47.1,
              primaryDriver: '调用频次增长拉动',
            )
          : null,
    ),
  );
}
