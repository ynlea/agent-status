import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/widgets/charts/movers_comparison_card.dart';
import 'package:qingya/ui/widgets/charts/multi_dim_ranking_grid.dart';
import 'package:qingya/ui/widgets/charts/token_composition_bar.dart';
import 'package:qingya/ui/widgets/charts/usage_trend_chart.dart';
import 'package:qingya/ui/widgets/common/dashboard_card.dart';
import 'package:qingya/ui/widgets/common/interactive_stat_tiles.dart';

List<UsageTrendPoint> _samplePoints() {
  return const [
    UsageTrendPoint(
      label: '12-05',
      title: '2026-12-05',
      metrics: UsageMetrics(
        realUsage: 1200000,
        estimatedCostUsd: 2.30,
        cacheHitRate: 0.72,
        eventCount: 110,
        avgTtftMs: 2400,
        avgTps: 65.0,
      ),
    ),
    UsageTrendPoint(
      label: '12-06',
      title: '2026-12-06',
      metrics: UsageMetrics(
        realUsage: 2600000,
        estimatedCostUsd: 4.80,
        cacheHitRate: 0.84,
        eventCount: 220,
        avgTtftMs: 1900,
        avgTps: 74.0,
      ),
    ),
    UsageTrendPoint(
      label: '12-07',
      title: '2026-12-07',
      metrics: UsageMetrics(
        realUsage: 1950000,
        estimatedCostUsd: 3.60,
        cacheHitRate: 0.79,
        eventCount: 165,
        avgTtftMs: 2150,
        avgTps: 70.0,
      ),
    ),
  ];
}

void main() {
  testWidgets(
    'UsageTrendChartCard renders dual-axis metrics, hover tooltip, and combo switching cleanly',
    (tester) async {
      tester.view.physicalSize = const Size(1100, 620);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      UsageTrendMetric primary = UsageTrendMetric.tokens;
      UsageTrendMetric? secondary = UsageTrendMetric.hitRate;

      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.light(),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => Padding(
                padding: const EdgeInsets.all(20),
                child: UsageTrendChartCard(
                  title: '消耗趋势',
                  points: _samplePoints(),
                  height: 260,
                  metric: primary,
                  secondaryMetric: secondary,
                  showMetricTabs: false,
                  showDualControls: true,
                  onMetricChanged: (m) => setState(() => primary = m),
                  onSecondaryMetricChanged: (m) =>
                      setState(() => secondary = m),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('左轴 · 总用量'), findsOneWidget);
      expect(find.text('右轴 · 缓存命中'), findsOneWidget);

      // 悬停中间点（12-06），同时浮现主指标与右轴辅指标读数
      final plotRect =
          tester.getRect(find.byKey(const Key('usage_trend_plot_area')));
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: Offset.zero);
      addTearDown(gesture.removePointer);

      await gesture.moveTo(plotRect.center);
      await tester.pump();
      expect(find.text('2026-12-06'), findsOneWidget);
      expect(find.text('84.0%'), findsOneWidget);

      // 打开轻量对比菜单，切换快捷组合「用量 × 费用」
      await tester.tap(find.text('切换对比'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('用量 × 费用'));
      await tester.pumpAndSettle();
      expect(find.text('右轴 · 估算费用'), findsOneWidget);

      // 再次打开对比菜单，切换「仅单指标」清除右轴叠加
      await tester.tap(find.text('切换对比'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('仅单指标'));
      await tester.pumpAndSettle();
      expect(find.textContaining('右轴 ·'), findsNothing);
      expect(find.text('叠加对比'), findsOneWidget);
    },
  );

  testWidgets(
    'InteractiveStatTiles supports primary selection and secondary overlay pin toggle',
    (tester) async {
      tester.view.physicalSize = const Size(1000, 420);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var primary = UsageTrendMetric.tokens;
      UsageTrendMetric? secondary = UsageTrendMetric.hitRate;

      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.dark(),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => Padding(
                padding: const EdgeInsets.all(16),
                child: InteractiveStatTiles<UsageTrendMetric>(
                  selectedId: primary,
                  secondaryId: secondary,
                  onSelect: (m) => setState(() => primary = m),
                  onToggleSecondary: (m) => setState(() {
                    secondary = secondary == m ? null : m;
                  }),
                  tiles: const [
                    InteractiveStatTileData(
                      id: UsageTrendMetric.tokens,
                      label: '总用量',
                      value: '5.75M',
                      subtext: '入 1.1M · 出 320K',
                      sparkline: [120, 260, 195],
                    ),
                    InteractiveStatTileData(
                      id: UsageTrendMetric.cost,
                      label: '估算费用',
                      value: '\$10.70',
                      subtext: '按定价表估算',
                      sparkline: [2.3, 4.8, 3.6],
                    ),
                    InteractiveStatTileData(
                      id: UsageTrendMetric.hitRate,
                      label: '缓存命中',
                      value: '78.4%',
                      subtext: '命中 4.2M',
                      sparkline: [72, 84, 79],
                    ),
                    InteractiveStatTileData(
                      id: UsageTrendMetric.events,
                      label: '调用次数',
                      value: '495',
                      subtext: '均次 11.6K',
                      sparkline: [110, 220, 165],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('主轴'), findsOneWidget);
      expect(find.text('× 辅轴'), findsOneWidget);
      expect(find.text('+ 叠加'), findsNWidgets(2));

      // 点击第一个「+ 叠加」（估算费用）将其切换为辅轴
      await tester.tap(find.text('+ 叠加').first);
      await tester.pumpAndSettle();
      expect(secondary, UsageTrendMetric.cost);
    },
  );

  testWidgets(
    'TokenAnatomyStripCard, MultiDimRankingGrid, MoversComparisonCard and CompactPerfStrip render cleanly on Neutral light & dark',
    (tester) async {
      const metrics = UsageMetrics(
        inputTokens: 1960000,
        outputTokens: 540000,
        reasoningTokens: 200000,
        cacheWriteTokens: 1080000,
        cacheHitTokens: 11020000,
        realUsage: 14800000,
        cacheHitRate: 0.784,
        estimatedCostUsd: 28.4,
        cacheSavedUsd: 19.6,
        eventCount: 1284,
        priced: true,
        avgTtftMs: 2400,
        avgTps: 68.2,
      );
      const currGroups = [
        UsageBreakdownGroup(
          key: 'claude-sonnet-4-6',
          metrics: UsageMetrics(realUsage: 6420000, eventCount: 420),
        ),
        UsageBreakdownGroup(
          key: 'gemini-3-pro',
          metrics: UsageMetrics(realUsage: 4180000, eventCount: 310),
        ),
        UsageBreakdownGroup(
          key: 'gpt-5.3-codex',
          metrics: UsageMetrics(realUsage: 2320000, eventCount: 190),
        ),
      ];
      const prevGroups = [
        UsageBreakdownGroup(
          key: 'claude-sonnet-4-6',
          metrics: UsageMetrics(realUsage: 5000000, eventCount: 360),
        ),
        UsageBreakdownGroup(
          key: 'deepseek-r1',
          metrics: UsageMetrics(realUsage: 1200000, eventCount: 100),
        ),
      ];

      for (final theme in [QingyaTheme.light(), QingyaTheme.dark()]) {
        tester.view.physicalSize = const Size(1280, 1400);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: Column(
                  children: [
                    CompactPerfStrip(
                      items: [
                        CompactPerfItem(
                          label: '平均首字',
                          value: '2.4s',
                          accent: QingyaPalette.light.working,
                          secondary: true,
                          gaugeProgress: 0.24,
                        ),
                        CompactPerfItem(
                          label: '平均速度',
                          value: '68.2 tok/s',
                          accent: QingyaPalette.light.chartRose,
                          gaugeProgress: 0.68,
                          gaugeReversed: true,
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    const TokenAnatomyStripCard(metrics: metrics),
                    const SizedBox(height: 16),
                    const MultiDimRankingGrid(
                      metric: UsageTrendMetric.tokens,
                      modelGroups: currGroups,
                      agentGroups: currGroups,
                      projectGroups: currGroups,
                      machineGroups: currGroups,
                    ),
                    const SizedBox(height: 16),
                    MoversComparisonCard(
                      current: const UsageBreakdown(
                        from: null,
                        to: null,
                        groupBy: 'model',
                        groups: currGroups,
                      ),
                      previous: const UsageBreakdown(
                        from: null,
                        to: null,
                        groupBy: 'model',
                        groups: prevGroups,
                      ),
                      groupBy: 'model',
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('省 \$19.60'), findsOneWidget);
        expect(find.text('Top 3 占 100%'), findsNWidgets(4));
        expect(find.text('回落最多'), findsOneWidget);
        expect(find.text('增长最多'), findsOneWidget);
        expect(find.byIcon(Icons.arrow_back_rounded), findsOneWidget);
        expect(find.byIcon(Icons.arrow_forward_rounded), findsOneWidget);
      }
    },
  );
}
