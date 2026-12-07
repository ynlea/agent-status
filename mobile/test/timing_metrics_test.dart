import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/domain/formatters.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/widgets/charts/multi_dim_ranking_grid.dart';
import 'package:qingya/ui/widgets/charts/usage_trend_chart.dart';

void main() {
  group('Timing & Bonus Metrics Models', () {
    test('UsageMetrics parses timing, tps, cache_saved_usd and reasoningRatio',
        () {
      final m = UsageMetrics.fromJson({
        'input_tokens': 12000,
        'output_tokens': 600,
        'reasoning_tokens': 400,
        'cache_hit_tokens': 80000,
        'real_usage': 93000,
        'estimated_cost_usd': 0.12,
        'cache_saved_usd': 0.36,
        'event_count': 4,
        'priced': true,
        'avg_ttft_ms': 850,
        'p50_ttft_ms': 780,
        'p90_ttft_ms': 1420,
        'ttft_count': 3,
        'avg_tps': 72.5,
        'peak_tps': 115.2,
        'tps_mode': 'stream',
        'tps_count': 3,
        'total_duration_ms': 18400,
      });

      expect(m.cacheSavedUsd, closeTo(0.36, 1e-9));
      expect(m.avgTtftMs, 850);
      expect(m.p50TtftMs, 780);
      expect(m.p90TtftMs, 1420);
      expect(m.ttftCount, 3);
      expect(m.avgTps, closeTo(72.5, 1e-9));
      expect(m.peakTps, closeTo(115.2, 1e-9));
      expect(m.tpsMode, 'stream');
      expect(m.tpsCount, 3);
      expect(m.totalDurationMs, 18400);
      expect(m.reasoningRatio, closeTo(0.4, 1e-9));
    });

    test('UsageEventItem parses timing, context_tokens and buffered_tail', () {
      final e = UsageEventItem.fromJson({
        'dedupe_key': 'k1',
        'machine_id': 'm1',
        'agent': 'antigravity',
        'model': 'gemini-2.5-pro',
        'input_tokens': 10000,
        'output_tokens': 800,
        'reasoning_tokens': 200,
        'cache_hit_tokens': 195000,
        'real_usage': 206000,
        'context_tokens': 205000,
        'effective_output': 1000,
        'cache_saved_usd': 0.42,
        'prompt_tier': 2,
        'duration_ms': 9000,
        'ttft_ms': 1000,
        'streaming_ms': 8000,
        'tps': 125.0,
        'tps_mode': 'stream',
        'buffered_tail': false,
      });

      expect(e.totalContextTokens, 205000);
      expect(e.outputTotal, 1000);
      expect(e.cacheSavedUsd, closeTo(0.42, 1e-9));
      expect(e.ttftMs, 1000);
      expect(e.streamingMs, 8000);
      expect(e.tps, closeTo(125.0, 1e-9));
      expect(e.tpsMode, 'stream');
      expect(e.bufferedTail, isFalse);
    });

    test('SessionUsageData parses context_trace and cache_anomaly_count', () {
      final data = SessionUsageData.fromJson({
        'summary': {'event_count': 2, 'real_usage': 50000},
        'cache_anomaly_count': 1,
        'context_trace': [
          {
            'at': '2026-04-01T10:00:00Z',
            'model': 'claude-sonnet-4-6',
            'context_tokens': 80000,
            'cache_hit_tokens': 70000,
            'cache_hit_rate': 0.875,
            'cache_anomaly': false,
          },
          {
            'at': '2026-04-01T10:02:00Z',
            'model': 'claude-sonnet-4-6',
            'context_tokens': 82000,
            'cache_hit_tokens': 4000,
            'cache_hit_rate': 0.048,
            'cache_anomaly': true,
            'anomaly_reason': '同模型命中率骤降 83%',
          },
        ],
      });

      expect(data.cacheAnomalyCount, 1);
      expect(data.contextTrace, hasLength(2));
      expect(data.contextTrace[1].cacheAnomaly, isTrue);
      expect(data.contextTrace[1].anomalyReason, contains('骤降'));
    });
  });

  group('Timing Formatters', () {
    test('empty values render as --', () {
      expect(formatTtftMs(null), '--');
      expect(formatTtftMs(0), '--');
      expect(formatTps(null), '--');
      expect(formatTps(0), '--');
      expect(formatCacheSavedUsd(null), '--');
      expect(formatCacheSavedUsd(0), '--');
      expect(formatDurationMs(0, empty: '--'), '--');
    });

    test('valid values format cleanly', () {
      expect(formatTtftMs(420), '420ms');
      expect(formatTtftMs(1350), '1.35s');
      expect(formatTps(64.25), '64.3 tok/s');
      expect(formatTps(142.8), '143 tok/s');
      expect(formatTpsModeLabel('stream'), '纯解码');
      expect(formatTpsModeLabel('whole'), '含等待');
      expect(formatPromptTierLabel(1), '>128k');
      expect(formatPromptTierLabel(2), '>200k');
      expect(formatCacheSavedUsd(1.25), '\$1.25');
    });
  });

  group('Chart & Ranking Metric Integration', () {
    testWidgets('MultiDimRankingGrid sorts tps desc and ttft asc with -- last',
        (tester) async {
      final groups = [
        const UsageBreakdownGroup(
          key: 'model-none',
          metrics: UsageMetrics(eventCount: 5, realUsage: 10000),
        ),
        const UsageBreakdownGroup(
          key: 'model-slow',
          metrics: UsageMetrics(
            eventCount: 5,
            realUsage: 10000,
            avgTps: 30.0,
            tpsMode: 'whole',
            tpsCount: 5,
            avgTtftMs: 2400,
            ttftCount: 5,
          ),
        ),
        const UsageBreakdownGroup(
          key: 'model-fast',
          metrics: UsageMetrics(
            eventCount: 5,
            realUsage: 10000,
            avgTps: 95.0,
            tpsMode: 'stream',
            tpsCount: 5,
            avgTtftMs: 420,
            ttftCount: 5,
          ),
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.light(),
          home: Scaffold(
            body: RankingSlotCard(
              title: '模型排行',
              dimension: 'model',
              metric: UsageTrendMetric.tps,
              groups: groups,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final fastDy = tester.getTopLeft(find.text('model-fast')).dy;
      final slowDy = tester.getTopLeft(find.text('model-slow')).dy;
      final noneDy = tester.getTopLeft(find.text('model-none')).dy;
      expect(fastDy, lessThan(slowDy));
      expect(slowDy, lessThan(noneDy));
      expect(find.text('--'), findsOneWidget);

      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.light(),
          home: Scaffold(
            body: RankingSlotCard(
              title: '模型排行',
              dimension: 'model',
              metric: UsageTrendMetric.ttft,
              groups: groups,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final ttftFastDy = tester.getTopLeft(find.text('model-fast')).dy;
      final ttftSlowDy = tester.getTopLeft(find.text('model-slow')).dy;
      final ttftNoneDy = tester.getTopLeft(find.text('model-none')).dy;
      expect(ttftFastDy, lessThan(ttftSlowDy));
      expect(ttftSlowDy, lessThan(ttftNoneDy));
    });
  });
}
