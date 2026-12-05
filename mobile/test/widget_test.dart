import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/widgets/charts/cache_efficiency_gauge.dart';
import 'package:qingya/ui/widgets/charts/donut_distribution_chart.dart';
import 'package:qingya/ui/widgets/charts/usage_trend_chart.dart';
import 'package:qingya/ui/widgets/common/dashboard_card.dart';

void main() {
  test('active session sort order', () {
    final sessions = [
      Session(
        machineId: 'm',
        agent: 'claude',
        sessionId: '1',
        displayName: 'a',
        state: SessionState.done,
        message: 'd',
      ),
      Session(
        machineId: 'm',
        agent: 'claude',
        sessionId: '2',
        displayName: 'b',
        state: SessionState.confirm,
        message: 'c',
      ),
      Session(
        machineId: 'm',
        agent: 'codex',
        sessionId: '3',
        displayName: 'c',
        state: SessionState.working,
        message: 'w',
      ),
      Session(
        machineId: 'm',
        agent: 'claude',
        sessionId: '4',
        displayName: 'idle',
        state: SessionState.idle,
        message: '',
      ),
    ];
    final active = sortActiveSessions(sessions);
    expect(active.map((e) => e.sessionId).toList(), ['2', '3', '1']);
  });

  test('HistoryEntry and SessionUsageData json parsing', () {
    final h = HistoryEntry.fromJson({
      'machine_id': 'm1',
      'machine_name': 'ThinkPad-X1',
      'agent': 'claude',
      'session_id': 's1',
      'display_name': 'auth',
      'from_state': 'working',
      'to_state': 'confirm',
      'message': 'need approval',
      'at': '2026-12-05T08:00:00Z',
    });
    expect(h.fromState, SessionState.working);
    expect(h.toState, SessionState.confirm);
    expect(h.title, 'need approval');

    final su = SessionUsageData.fromJson({
      'machine_id': 'm1',
      'agent': 'claude',
      'session_id': 's1',
      'bucket_minutes': 5,
      'summary': {
        'input_tokens': 100,
        'output_tokens': 50,
        'real_usage': 150,
        'event_count': 2,
        'priced': true,
        'estimated_cost_usd': 0.01,
      },
      'models': [
        {
          'key': 'claude-sonnet-4-5',
          'real_usage': 150,
          'event_count': 2,
        }
      ],
      'series': [
        {
          'bucket': '16:00',
          'at': '2026-12-05T08:00:00Z',
          'real_usage': 150,
          'event_count': 2,
        }
      ],
    });
    expect(su.summary.realUsage, 150);
    expect(su.models.length, 1);
    expect(su.series.single.bucket, '16:00');
  });

  testWidgets('Syncfusion charts & equal-height KPI row render without errors',
      (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final pts = [
      UsageTrendPoint(
        label: '10:00',
        title: '12-05 10:00',
        metrics: const UsageMetrics(
          realUsage: 1200000,
          estimatedCostUsd: 0.42,
          eventCount: 18,
          cacheHitRate: 0.91,
        ),
        byAgent: const {
          'claude': UsageMetrics(realUsage: 800000, eventCount: 12),
          'codex': UsageMetrics(realUsage: 400000, eventCount: 6),
        },
      ),
      UsageTrendPoint(
        label: '11:00',
        title: '12-05 11:00',
        metrics: const UsageMetrics(
          realUsage: 2400000,
          estimatedCostUsd: 0.85,
          eventCount: 32,
          cacheHitRate: 0.94,
        ),
        byAgent: const {
          'claude': UsageMetrics(realUsage: 1500000, eventCount: 20),
          'codex': UsageMetrics(realUsage: 900000, eventCount: 12),
        },
      ),
    ];

    const sampleMetrics = UsageMetrics(
      inputTokens: 120000,
      outputTokens: 32000,
      cacheWriteTokens: 45000,
      cacheHitTokens: 2800000,
      realUsage: 2997000,
      cacheHitRate: 0.94,
      estimatedCostUsd: 1.25,
      eventCount: 50,
      priced: true,
    );

    final kpi1Key = GlobalKey();
    final kpi2Key = GlobalKey();
    final trendKey = GlobalKey();
    final gaugeKey = GlobalKey();

    await tester.pumpWidget(
      MaterialApp(
        theme: QingyaTheme.light(),
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                SizedBox(
                  height: 120,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: KeyedSubtree(
                          key: kpi1Key,
                          child: const KpiMetricCard(
                            label: '在线设备',
                            value: '3 / 4',
                            icon: Icons.devices_rounded,
                            progress: 0.75,
                            subtext: '1 台离线',
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: KeyedSubtree(
                          key: kpi2Key,
                          child: const KpiMetricCard(
                            label: '今日用量',
                            value: '3.0M',
                            icon: Icons.toll_rounded,
                            sparkline: [1.2, 2.4, 1.8, 3.0],
                            subtext: '入 120K · 出 32K',
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                SizedBox(
                  height: 400,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        flex: 8,
                        child: KeyedSubtree(
                          key: trendKey,
                          child: UsageTrendChartCard(
                            title: '今日趋势',
                            points: pts,
                            expandHeight: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        flex: 4,
                        child: KeyedSubtree(
                          key: gaugeKey,
                          child: const CacheEfficiencyGaugeCard(
                            metrics: sampleMetrics,
                            expandHeight: true,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                const DonutDistributionChart(
                  slices: [
                    DonutSlice(
                      key: 'claude',
                      label: 'Claude',
                      value: 60,
                      color: Colors.deepOrange,
                      formattedValue: '60%',
                    ),
                    DonutSlice(
                      key: 'codex',
                      label: 'Codex',
                      value: 40,
                      color: Colors.teal,
                      formattedValue: '40%',
                    ),
                  ],
                  centerTitle: '总消耗',
                  centerValue: '3.0M',
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 验证卡片严格等高对齐
    expect(
      tester.getSize(find.byKey(kpi1Key)).height,
      equals(tester.getSize(find.byKey(kpi2Key)).height),
    );
    expect(
      tester.getSize(find.byKey(trendKey)).height,
      equals(tester.getSize(find.byKey(gaugeKey)).height),
    );
  });
}
