import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/widgets/charts/activity_heatmap_card.dart';
import 'package:qingya/ui/widgets/charts/cache_efficiency_gauge.dart';
import 'package:qingya/ui/widgets/charts/device_activity_strip.dart';
import 'package:qingya/ui/widgets/charts/movers_comparison_card.dart';
import 'package:qingya/ui/widgets/charts/multi_dim_ranking_grid.dart';
import 'package:qingya/ui/widgets/charts/rhythm_grid_card.dart';
import 'package:qingya/ui/widgets/charts/token_composition_bar.dart';
import 'package:qingya/ui/widgets/charts/usage_trend_chart.dart';
import 'package:qingya/ui/widgets/common/dashboard_card.dart';
import 'package:qingya/ui/widgets/common/interactive_stat_tiles.dart';
import 'package:qingya/ui/widgets/common/liquid_nav_bar.dart';
import 'package:qingya/ui/widgets/session_card.dart';

void main() {
  test('active session sort order', () {
    final sessions = [
      const Session(
        machineId: 'm',
        agent: 'claude',
        sessionId: '1',
        displayName: 'a',
        state: SessionState.done,
        message: 'd',
      ),
      const Session(
        machineId: 'm',
        agent: 'claude',
        sessionId: '2',
        displayName: 'b',
        state: SessionState.confirm,
        message: 'c',
      ),
      const Session(
        machineId: 'm',
        agent: 'codex',
        sessionId: '3',
        displayName: 'c',
        state: SessionState.working,
        message: 'w',
      ),
      const Session(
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

  testWidgets(
    'Desktop MetricStrip & Syncfusion charts render cleanly with equal heights',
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
                  const MetricStrip(
                    items: [
                      MetricStripItem(
                        label: '在线设备',
                        value: '3 / 4',
                        progress: 0.75,
                        subtext: '1 台离线',
                      ),
                      MetricStripItem(
                        label: '今日用量',
                        value: '3.0M',
                        subtext: '入 120K · 出 32K',
                      ),
                      MetricStripItem(
                        label: '今日费用',
                        value: '\$1.25',
                        subtext: '50 次调用',
                      ),
                      MetricStripItem(
                        label: '缓存命中',
                        value: '94%',
                        subtext: '命中 2.8M',
                      ),
                    ],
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
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        tester.getSize(find.byKey(trendKey)).height,
        equals(tester.getSize(find.byKey(gaugeKey)).height),
      );
    },
  );

  testWidgets(
    'Mobile LiquidGlassNavBar, 2x2 MetricStrip & SessionCard render in dark mode',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var selectedTab = 0;

      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.dark(),
          home: StatefulBuilder(
            builder: (context, setState) => Scaffold(
              body: Stack(
                children: [
                  ListView(
                    padding: const EdgeInsets.fromLTRB(
                      16,
                      16,
                      16,
                      kFloatingDockClearance,
                    ),
                    children: [
                      const MetricStrip(
                        items: [
                          MetricStripItem(label: '活跃会话', value: '2'),
                          MetricStripItem(label: '在线设备', value: '3 / 4'),
                          MetricStripItem(label: '今日用量', value: '3.0M'),
                          MetricStripItem(label: '今日费用', value: '\$1.25'),
                        ],
                      ),
                      const SizedBox(height: 14),
                      SessionCard(
                        session: const Session(
                          machineId: 'm-1',
                          machineName: 'ThinkPad-X1',
                          agent: 'claude',
                          sessionId: 's-1',
                          displayName: 'agent-status',
                          cwd: '/home/dev/projects/agent-status',
                          state: SessionState.confirm,
                          message: '请确认执行数据库迁移脚本',
                          realUsage: 1280000,
                        ),
                        subagentCount: 2,
                        onTap: () {},
                      ),
                    ],
                  ),
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: LiquidGlassNavBar(
                      currentIndex: selectedTab,
                      onTap: (idx) => setState(() => selectedTab = idx),
                      items: const [
                        LiquidNavItem(
                          label: '总览',
                          icon: Icons.grid_view_outlined,
                          activeIcon: Icons.grid_view_rounded,
                        ),
                        LiquidNavItem(
                          label: '会话',
                          icon: Icons.bolt_outlined,
                          activeIcon: Icons.bolt_rounded,
                          badgeCount: 1,
                        ),
                        LiquidNavItem(
                          label: '设备',
                          icon: Icons.dns_outlined,
                          activeIcon: Icons.dns_rounded,
                        ),
                        LiquidNavItem(
                          label: '用量',
                          icon: Icons.bar_chart_outlined,
                          activeIcon: Icons.bar_chart_rounded,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('请确认执行数据库迁移脚本'), findsOneWidget);
      await tester.tap(find.text('会话'));
      await tester.pumpAndSettle();
      expect(selectedTab, 1);
    },
  );

  test('Color presets maintain 3-tier surface order in light and dark', () {
    for (final preset in AppColorPreset.values) {
      final light = QingyaPalette.resolve(Brightness.light, preset);
      final dark = QingyaPalette.resolve(Brightness.dark, preset);
      expect(light.canvas, isNot(equals(light.scaffold)));
      expect(light.scaffold, isNot(equals(light.card)));
      expect(dark.canvas, isNot(equals(dark.scaffold)));
      expect(dark.scaffold, isNot(equals(dark.card)));
      expect(light.cacheRateColor(0.95), isA<Color>());
      expect(dark.heatmapValueColor(0.5), isA<Color>());
    }
  });

  testWidgets(
    'Desktop rich insight cards render without overflow and support selection',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 960);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var activeMetric = UsageTrendMetric.tokens;
      final now = DateTime.now();
      const sampleMetrics = UsageMetrics(
        inputTokens: 180000,
        outputTokens: 42000,
        reasoningTokens: 12000,
        cacheWriteTokens: 56000,
        cacheHitTokens: 3200000,
        realUsage: 3490000,
        cacheHitRate: 0.946,
        estimatedCostUsd: 1.48,
        eventCount: 64,
        priced: true,
      );
      const modelGroups = [
        UsageBreakdownGroup(key: 'claude-sonnet-4-5', metrics: sampleMetrics),
        UsageBreakdownGroup(
          key: 'gpt-5.2',
          metrics: UsageMetrics(
            realUsage: 1400000,
            eventCount: 28,
            estimatedCostUsd: 0.62,
            priced: true,
            cacheHitRate: 0.88,
          ),
        ),
      ];
      const prevGroups = [
        UsageBreakdownGroup(
          key: 'claude-sonnet-4-5',
          metrics: UsageMetrics(realUsage: 2200000, eventCount: 40),
        ),
        UsageBreakdownGroup(
          key: 'gpt-5.2',
          metrics: UsageMetrics(realUsage: 1900000, eventCount: 36),
        ),
      ];
      final hourKey =
          '${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}T14';
      final dayKey =
          '${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';

      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.light(preset: AppColorPreset.warm),
          home: StatefulBuilder(
            builder: (context, setState) => Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ActiveFilterStrip(
                      chips: [
                        ActiveFilterChipData(
                          dimension: '渠道',
                          label: 'Claude',
                          onRemove: () {},
                        ),
                      ],
                      onClearAll: () {},
                    ),
                    InteractiveStatTiles<UsageTrendMetric>(
                      selectedId: activeMetric,
                      onSelect: (m) => setState(() => activeMetric = m),
                      tiles: const [
                        InteractiveStatTileData(
                          id: UsageTrendMetric.tokens,
                          label: '总用量',
                          value: '3.5M',
                          deltaText: '+18%',
                          deltaTrend: 1,
                          subtext: '入 180K · 出 54K',
                          sparkline: [10, 22, 18, 35, 29, 44],
                        ),
                        InteractiveStatTileData(
                          id: UsageTrendMetric.cost,
                          label: '估算费用',
                          value: '\$1.48',
                          deltaText: '-6%',
                          deltaTrend: -1,
                          subtext: '64 次调用',
                          sparkline: [0.2, 0.3, 0.25, 0.4, 0.35, 0.5],
                        ),
                        InteractiveStatTileData(
                          id: UsageTrendMetric.hitRate,
                          label: '缓存命中',
                          value: '94.6%',
                          deltaText: '+1.2pp',
                          deltaTrend: 1,
                          subtext: '命中 3.2M',
                          sparkline: [88, 91, 93, 94, 95, 94.6],
                        ),
                        InteractiveStatTileData(
                          id: UsageTrendMetric.events,
                          label: '调用次数',
                          value: '64',
                          subtext: '均次 54K',
                          sparkline: [6, 12, 9, 14, 11, 12],
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    const TokenAnatomyStripCard(metrics: sampleMetrics),
                    const SizedBox(height: 16),
                    MultiDimRankingGrid(
                      metric: activeMetric,
                      modelGroups: modelGroups,
                      agentGroups: const [
                        UsageBreakdownGroup(
                          key: 'claude',
                          metrics: sampleMetrics,
                        ),
                      ],
                      projectGroups: const [
                        UsageBreakdownGroup(
                          key: 'ThinkPad\x1f/home/u/projects/agent-status',
                          metrics: sampleMetrics,
                        ),
                      ],
                      machineGroups: const [
                        UsageBreakdownGroup(
                          key: 'ThinkPad-X1',
                          metrics: sampleMetrics,
                        ),
                      ],
                      selectedAgent: 'claude',
                    ),
                    const SizedBox(height: 16),
                    SizedBox(
                      height: 312,
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(
                            child: ActivityHeatmapCard(
                              data: UsageBreakdown(
                                from: now.subtract(const Duration(days: 7)),
                                to: now,
                                groupBy: 'day',
                                groups: [
                                  UsageBreakdownGroup(
                                    key: dayKey,
                                    metrics: sampleMetrics,
                                  ),
                                ],
                              ),
                              isDesktop: true,
                              expandHeight: true,
                            ),
                          ),
                          const SizedBox(width: 18),
                          Expanded(
                            child: RhythmGridCard(
                              hourlyData: UsageBreakdown(
                                from: now.subtract(const Duration(days: 14)),
                                to: now,
                                groupBy: 'hour',
                                groups: [
                                  UsageBreakdownGroup(
                                    key: hourKey,
                                    metrics: sampleMetrics,
                                  ),
                                ],
                              ),
                              expandHeight: true,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    MoversComparisonCard(
                      current: UsageBreakdown(
                        from: now.subtract(const Duration(days: 7)),
                        to: now,
                        groupBy: 'model',
                        groups: modelGroups,
                      ),
                      previous: UsageBreakdown(
                        from: now.subtract(const Duration(days: 14)),
                        to: now.subtract(const Duration(days: 7)),
                        groupBy: 'model',
                        groups: prevGroups,
                      ),
                      groupBy: 'model',
                    ),
                    const SizedBox(height: 16),
                    const DeviceActivityStripCard(
                      machines: [
                        Machine(
                          machineId: 'm-1',
                          machineName: 'ThinkPad-X1',
                          platform: 'linux',
                          version: 'v1.18.0',
                          online: true,
                        ),
                      ],
                      sessions: [],
                      todayByMachine: {'ThinkPad-X1': sampleMetrics},
                      hourlyByMachine: {
                        'm-1': [0, 100, 300, 0, 500, 900, 700, 0, 200, 400, 600, 800],
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('估算费用'));
      await tester.pumpAndSettle();
      expect(activeMetric, UsageTrendMetric.cost);
      expect(find.text('增长最多'), findsOneWidget);
      expect(find.text('回落最多'), findsOneWidget);
    },
  );

  testWidgets(
    'Mobile rich cards render cleanly in dark slate theme without overflow',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final now = DateTime.now();
      const sampleMetrics = UsageMetrics(
        inputTokens: 90000,
        outputTokens: 20000,
        cacheWriteTokens: 15000,
        cacheHitTokens: 1200000,
        realUsage: 1325000,
        cacheHitRate: 0.92,
        estimatedCostUsd: 0.52,
        eventCount: 24,
        priced: true,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.dark(preset: AppColorPreset.slate),
          home: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const TokenAnatomyStripCard(metrics: sampleMetrics),
                  const SizedBox(height: 14),
                  const DeviceActivityStripCard(
                    machines: [
                      Machine(
                        machineId: 'm-1',
                        machineName: 'MacBook-Pro',
                        platform: 'darwin',
                        version: 'v1.18.0',
                        online: true,
                      ),
                    ],
                    sessions: [],
                    todayByMachine: {'MacBook-Pro': sampleMetrics},
                    hourlyByMachine: {
                      'm-1': [0, 120, 0, 400, 600, 900, 500, 0, 300, 420, 800, 1000],
                    },
                  ),
                  const SizedBox(height: 14),
                  RhythmGridCard(
                    hourlyData: UsageBreakdown(
                      from: now.subtract(const Duration(days: 14)),
                      to: now,
                      groupBy: 'hour',
                      groups: const [],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('词元构成'), findsOneWidget);
      expect(find.text('设备活跃'), findsOneWidget);
      expect(find.text('工作节律'), findsOneWidget);
    },
  );
}
