import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/repo/usage_repository.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/widgets/charts/usage_trend_chart.dart';
import 'package:qingya/ui/widgets/usage_insight/usage_insight_charts.dart';
import 'package:syncfusion_flutter_charts/charts.dart';

void main() {
  test(
    'Historical single-day custom UsageQueryState.trendSlots anchors to customFrom..customTo',
    () {
      final fakeNow = DateTime(2026, 12, 7, 15, 30);
      final targetDay = DateTime(2026, 11, 20);
      final q = UsageQueryState(
        preset: UsageRangePreset.custom,
        customFrom: DateTime(targetDay.year, targetDay.month, targetDay.day),
        customTo: DateTime(
          targetDay.year,
          targetDay.month,
          targetDay.day,
          23,
          59,
          59,
        ),
      );

      expect(q.trendByHourAt(fakeNow), isTrue);
      final slots = q.trendSlots(fakeNow);
      expect(slots.length, 24);
      expect(slots.first, DateTime(2026, 11, 20, 0));
      expect(slots.last, DateTime(2026, 11, 20, 23));
      // 绝不锚定到 DateTime.now()（12-07）
      expect(slots.every((s) => s.month == 11 && s.day == 20), isTrue);

      final trend = UsageBreakdown(
        from: q.customFrom,
        to: q.customTo,
        groupBy: 'hour',
        groups: const [
          UsageBreakdownGroup(
            key: '2026-11-20T09',
            metrics: UsageMetrics(
              realUsage: 1500000,
              estimatedCostUsd: 1.25,
              eventCount: 12,
            ),
          ),
          UsageBreakdownGroup(
            key: '2026-11-20T18',
            metrics: UsageMetrics(
              realUsage: 3200000,
              estimatedCostUsd: 2.80,
              eventCount: 25,
            ),
          ),
        ],
      );

      final points = buildUsageTrendPoints(
        trend: trend,
        agentTrend: null,
        byHour: q.trendByHourAt(fakeNow),
        bucketed: q.trendBucketed,
        slots: slots,
      );
      expect(points.length, 24);
      expect(points[9].title, '11-20 09:00');
      expect(points[9].metrics.realUsage, 1500000);
      expect(points[18].title, '11-20 18:00');
      expect(points[18].metrics.realUsage, 3200000);
      expect(points[0].metrics.realUsage, 0);
    },
  );

  test(
    'buildUsageTrendPoints keeps empty hourly slots at zero without UTC key fallback ghosting',
    () {
      // 模拟跨天 24 小时槽位（12-07 10:00 .. 12-08 09:00），仅在 17:00 与 21:00 有数据
      final start = DateTime(2026, 12, 7, 10);
      final slots = [
        for (var i = 0; i < 24; i++) start.add(Duration(hours: i)),
      ];
      const m17 = UsageMetrics(
        realUsage: 76000000,
        estimatedCostUsd: 30.0,
        eventCount: 271,
      );
      const m21 = UsageMetrics(
        realUsage: 60000000,
        estimatedCostUsd: 18.0,
        eventCount: 279,
      );
      final trend = UsageBreakdown(
        from: start,
        to: start.add(const Duration(hours: 24)),
        groupBy: 'hour',
        groups: const [
          UsageBreakdownGroup(key: '2026-12-07T17', metrics: m17),
          UsageBreakdownGroup(key: '2026-12-07T21', metrics: m21),
        ],
      );
      final agentTrend = UsageBreakdown(
        from: start,
        to: start.add(const Duration(hours: 24)),
        groupBy: 'hour_agent',
        groups: const [
          UsageBreakdownGroup(key: '2026-12-07T17|antigravity', metrics: m17),
          UsageBreakdownGroup(key: '2026-12-07T21|antigravity', metrics: m21),
        ],
      );

      final points = buildUsageTrendPoints(
        trend: trend,
        agentTrend: agentTrend,
        byHour: true,
        bucketed: false,
        slots: slots,
      );

      expect(points.length, 24);
      // 索引 7 = 12-07 17:00，索引 11 = 12-07 21:00；其余 22 个空槽（含次日 01:00 与 05:00）必须严格为 0
      for (var i = 0; i < points.length; i++) {
        if (i == 7) {
          expect(points[i].metrics.realUsage, 76000000);
          expect(points[i].byAgent['antigravity']?.eventCount, 271);
        } else if (i == 11) {
          expect(points[i].metrics.realUsage, 60000000);
          expect(points[i].byAgent['antigravity']?.eventCount, 279);
        } else {
          expect(
            points[i].metrics.realUsage,
            0,
            reason: 'slot ${points[i].title} should stay empty',
          );
          expect(points[i].metrics.eventCount, 0);
          expect(points[i].byAgent, isEmpty);
        }
      }
    },
  );

  test(
    'alignDualComparePoints aligns sparse buckets by offset and keeps X-axis monotonic in current period',
    () {
      // 上期有 4 个稀疏桶（12-01..12-07），本期只有 2 个稀疏桶（12-08, 12-12）
      const current = [
        UsageBreakdownGroup(
          key: '2026-12-08',
          metrics: UsageMetrics(realUsage: 100),
        ),
        UsageBreakdownGroup(
          key: '2026-12-12',
          metrics: UsageMetrics(realUsage: 300),
        ),
      ];
      const previous = [
        UsageBreakdownGroup(
          key: '2026-12-01',
          metrics: UsageMetrics(realUsage: 50),
        ),
        UsageBreakdownGroup(
          key: '2026-12-02',
          metrics: UsageMetrics(realUsage: 60),
        ),
        UsageBreakdownGroup(
          key: '2026-12-04',
          metrics: UsageMetrics(realUsage: 80),
        ),
        UsageBreakdownGroup(
          key: '2026-12-07',
          metrics: UsageMetrics(realUsage: 90),
        ),
      ];

      final aligned = alignDualComparePoints(
        current: current,
        previous: previous,
        byHour: false,
      );

      expect(
        aligned.map((p) => p.label).toList(),
        ['12-08', '12-09', '12-10', '12-11', '12-12', '12-13', '12-14'],
      );
      // 曲线按相对天偏移一一对齐，空桶自动补 0
      expect(
        aligned.map((p) => p.curr).toList(),
        [100, 0, 0, 0, 300, 0, 0],
      );
      expect(
        aligned.map((p) => p.prev).toList(),
        [50, 60, 0, 80, 0, 0, 90],
      );
      expect(
        aligned.map((p) => p.prevLabel).toList(),
        ['12-01', '12-02', '12-03', '12-04', '12-05', '12-06', '12-07'],
      );
    },
  );

  testWidgets(
    'InsightDualCompareChart renders aligned monotonic current-period points when previous has more buckets',
    (tester) async {
      const current = [
        UsageBreakdownGroup(
          key: '2026-12-09',
          metrics: UsageMetrics(realUsage: 420000),
        ),
      ];
      const previous = [
        UsageBreakdownGroup(
          key: '2026-12-01',
          metrics: UsageMetrics(realUsage: 110000),
        ),
        UsageBreakdownGroup(
          key: '2026-12-02',
          metrics: UsageMetrics(realUsage: 210000),
        ),
        UsageBreakdownGroup(
          key: '2026-12-05',
          metrics: UsageMetrics(realUsage: 310000),
        ),
        UsageBreakdownGroup(
          key: '2026-12-07',
          metrics: UsageMetrics(realUsage: 410000),
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.light(),
          home: Scaffold(
            body: SizedBox(
              width: 540,
              height: 360,
              child: InsightDualCompareChart(
                current: current,
                previous: previous,
                byHour: false,
                currentFrom: DateTime(2026, 12, 8),
                currentTo: DateTime(2026, 12, 14),
                previousFrom: DateTime(2026, 12, 1),
                previousTo: DateTime(2026, 12, 7),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final chart = tester.widget<SfCartesianChart>(
        find.byType(SfCartesianChart),
      );
      expect(chart.series.length, 2);
      final currSeries =
          chart.series[0] as SplineAreaSeries<DualTrendPoint, String>;
      final pts = currSeries.dataSource!;
      expect(
        pts.map((p) => p.label).toList(),
        ['12-08', '12-09', '12-10', '12-11', '12-12', '12-13', '12-14'],
      );
      // 12-09 落在 offset 1，与上期 12-02 对齐，不再被拉到 index 0
      expect(pts[0].curr, 0);
      expect(pts[0].prev, 110000);
      expect(pts[1].curr, 420000);
      expect(pts[1].prev, 210000);
      expect(pts[4].prev, 310000);
      expect(pts[6].prev, 410000);
    },
  );
}
