import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/widgets/charts/usage_trend_chart.dart';

List<UsageTrendPoint> _hourlyPoints() {
  final values = <int>[
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    12000000,
    45000000,
    125000000,
    121000000,
    68000000,
    66000000,
    112000000,
  ];
  return [
    for (var h = 0; h < values.length; h++)
      UsageTrendPoint(
        label: '${h.toString().padLeft(2, '0')}:00',
        title: '12-07 ${h.toString().padLeft(2, '0')}:00',
        metrics: UsageMetrics(
          realUsage: values[h],
          estimatedCostUsd: values[h] / 5000000.0,
          eventCount: values[h] > 0 ? 10 : 0,
        ),
      ),
  ];
}

void main() {
  testWidgets(
    'UsageTrendChartCard hover trackball aligns with cursor X coordinate',
    (tester) async {
      tester.view.physicalSize = const Size(1100, 520);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.dark(),
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(24),
              child: UsageTrendChartCard(
                title: '按小时趋势',
                points: _hourlyPoints(),
                height: 260,
                showMetricTabs: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final chartRect = tester.getRect(find.byType(UsageTrendChartCard));
      final hoverY = chartRect.top + chartRect.height * 0.55;

      // Interpolate plot area X directly from the first (00:00) and last (14:00)
      // rendered axis ticks, or find the 08:00 and 10:00 axis ticks directly.
      // Note: Syncfusion renders axis labels via CustomPainter, so compute plot
      // bounds by locating the chart's RenderBehaviorArea inside the render tree.
      Rect? plotRect;
      void visit(RenderObject node) {
        if (node.runtimeType.toString() == 'RenderBehaviorArea' &&
            node is RenderBox) {
          final topLeft = node.localToGlobal(Offset.zero);
          plotRect = topLeft & node.size;
          return;
        }
        node.visitChildren(visit);
      }

      visit(tester.renderObject(find.byType(UsageTrendChartCard)));
      expect(plotRect, isNotNull);
      // Confirm Y-axis occupies meaningful left offset (> 30px) just like real UI.
      expect(plotRect!.left - chartRect.left, greaterThan(30));

      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: Offset.zero);
      addTearDown(gesture.removePointer);

      // Hover directly over slot 8 (08:00 out of 0..14 -> 8/14 of plot width).
      final x08 = plotRect!.left + plotRect!.width * (8 / 14);
      await gesture.moveTo(Offset(x08, hoverY));
      await tester.pump();
      expect(find.text('12-07 08:00'), findsOneWidget);

      // Hover directly over slot 10 (10:00 out of 0..14 -> 10/14 of plot width).
      final x10 = plotRect!.left + plotRect!.width * (10 / 14);
      await gesture.moveTo(Offset(x10, hoverY));
      await tester.pump();
      expect(find.text('12-07 10:00'), findsOneWidget);

      // Hover directly over slot 0 (00:00 -> plot left edge).
      await gesture.moveTo(Offset(plotRect!.left + 2, hoverY));
      await tester.pump();
      expect(find.text('12-07 00:00'), findsOneWidget);

      // Moving pointer outside chart hides trackball tooltip cleanly.
      await gesture.moveTo(const Offset(2, 2));
      await tester.pump();
      expect(find.text('12-07 00:00'), findsNothing);
    },
  );
}
