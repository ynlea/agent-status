import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/api/rest_client.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/usage_repository.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/pages/usage_page.dart';
import 'package:qingya/ui/widgets/charts/usage_trend_chart.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _RecordingStackClient extends RestClient {
  _RecordingStackClient() : super(baseUrl: 'https://example.test', apiKey: 'k');

  final List<String> requestedGroupBys = <String>[];

  static const _m = UsageMetrics(
    inputTokens: 1000,
    outputTokens: 200,
    cacheHitTokens: 8800,
    realUsage: 10000,
    estimatedCostUsd: 0.42,
    eventCount: 5,
    priced: true,
  );

  @override
  Future<UsageSummary> fetchUsageSummary({
    required DateTime from,
    required DateTime to,
    String? machineId,
    String? agent,
    String? model,
  }) async {
    return UsageSummary(from: from, to: to, metrics: _m);
  }

  @override
  Future<UsageBreakdown> fetchUsageBreakdown({
    required DateTime from,
    required DateTime to,
    String groupBy = 'model',
    String? machineId,
    String? agent,
    String? model,
  }) async {
    requestedGroupBys.add(groupBy);
    final key = switch (groupBy) {
      'day_agent' => '2026-12-07|claude',
      'day_model' => '2026-12-07|claude-sonnet-4-5',
      'day_project' => '2026-12-07|Mac-Pro\x1f/work/qingya',
      'day_machine' => '2026-12-07|Mac-Pro',
      'hour_model' => '2026-12-07T10|claude-sonnet-4-5',
      'day' => '2026-12-07',
      'hour' => '2026-12-07T10',
      _ => 'claude-sonnet-4-5',
    };
    return UsageBreakdown(
      from: from,
      to: to,
      groupBy: groupBy,
      groups: const [UsageBreakdownGroup(key: 'placeholder', metrics: _m)]
          .map((_) => UsageBreakdownGroup(key: key, metrics: _m))
          .toList(),
    );
  }
}

void main() {
  test(
    'buildUsageTrendPoints preserves non-agent key casing and splits on first delimiter',
    () {
      final slots = [DateTime(2026, 12, 8), DateTime(2026, 12, 9)];
      const trend = UsageBreakdown(
        from: null,
        to: null,
        groupBy: 'day',
        groups: [
          UsageBreakdownGroup(
            key: '2026-12-08',
            metrics: UsageMetrics(realUsage: 300, eventCount: 3),
          ),
          UsageBreakdownGroup(
            key: '2026-12-09',
            metrics: UsageMetrics(realUsage: 500, eventCount: 5),
          ),
        ],
      );
      const projectStack = UsageBreakdown(
        from: null,
        to: null,
        groupBy: 'day_project',
        groups: [
          UsageBreakdownGroup(
            key: '2026-12-08|Mac-Pro\x1f/work/AgentStatus',
            metrics: UsageMetrics(realUsage: 200, eventCount: 2),
          ),
          UsageBreakdownGroup(
            key: '2026-12-08|Win-Desk\x1fD:\\Proj\\AgentStatus',
            metrics: UsageMetrics(realUsage: 100, eventCount: 1),
          ),
        ],
      );

      final pts = buildUsageTrendPoints(
        trend: trend,
        agentTrend: null,
        stackTrend: projectStack,
        stackDimension: UsageTrendStackDimension.project,
        byHour: false,
        bucketed: false,
        slots: slots,
      );

      expect(pts.length, 2);
      expect(
        pts[0].byStack.keys.toList(),
        ['Mac-Pro\x1f/work/AgentStatus', 'Win-Desk\x1fD:\\Proj\\AgentStatus'],
      );
      expect(pts[0].byStack['Mac-Pro\x1f/work/AgentStatus']?.realUsage, 200);
      expect(pts[1].byStack, isEmpty);
    },
  );

  testWidgets(
    'UsageTrendChartCard supports 4-dimension stacking, Top-5 + 其他 grouping, project disambiguation and focus reset',
    (tester) async {
      tester.view.physicalSize = const Size(1100, 620);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var dim = UsageTrendStackDimension.agent;
      var metric = UsageTrendMetric.tokens;

      List<UsageTrendPoint> pointsFor(UsageTrendStackDimension d) {
        final stackMap0 = switch (d) {
          UsageTrendStackDimension.agent => const {
              'claude': UsageMetrics(realUsage: 500000, eventCount: 5),
              'codex': UsageMetrics(realUsage: 300000, eventCount: 3),
            },
          UsageTrendStackDimension.model => const {
              'claude-sonnet-4-5': UsageMetrics(realUsage: 600000, eventCount: 6),
              'gpt-5.2': UsageMetrics(realUsage: 500000, eventCount: 5),
              'deepseek-v4': UsageMetrics(realUsage: 400000, eventCount: 4),
              'claude-opus-4-1': UsageMetrics(realUsage: 300000, eventCount: 3),
              'gemini-2.5-pro': UsageMetrics(realUsage: 200000, eventCount: 2),
              'qwen3-coder': UsageMetrics(realUsage: 100000, eventCount: 1),
              'glm-4.7': UsageMetrics(realUsage: 50000, eventCount: 1),
            },
          UsageTrendStackDimension.project => const {
              'Mac-Pro\x1f/work/agent-status':
                  UsageMetrics(realUsage: 600000, eventCount: 6),
              'Win-Desk\x1fD:\\code\\agent-status':
                  UsageMetrics(realUsage: 300000, eventCount: 3),
              'Linux-Box\x1f/srv/api':
                  UsageMetrics(realUsage: 150000, eventCount: 2),
            },
          UsageTrendStackDimension.machine => const {
              'Mac-Pro': UsageMetrics(realUsage: 650000, eventCount: 6),
              'Win-Desk': UsageMetrics(realUsage: 350000, eventCount: 4),
            },
        };
        return [
          UsageTrendPoint(
            label: '12-08',
            title: '2026-12-08',
            metrics: const UsageMetrics(
              realUsage: 1000000,
              estimatedCostUsd: 2.5,
              cacheHitRate: 0.88,
              eventCount: 10,
            ),
            byAgent: d == UsageTrendStackDimension.agent ? stackMap0 : const {},
            byStack: stackMap0,
          ),
          UsageTrendPoint(
            label: '12-09',
            title: '2026-12-09',
            metrics: const UsageMetrics(
              realUsage: 1200000,
              estimatedCostUsd: 3.1,
              cacheHitRate: 0.91,
              eventCount: 12,
            ),
            byAgent: d == UsageTrendStackDimension.agent ? stackMap0 : const {},
            byStack: stackMap0,
          ),
        ];
      }

      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.dark(),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => Padding(
                padding: const EdgeInsets.all(20),
                child: UsageTrendChartCard(
                  title: '消耗趋势',
                  points: pointsFor(dim),
                  height: 260,
                  metric: metric,
                  secondaryMetric: UsageTrendMetric.hitRate,
                  showMetricTabs: false,
                  showDualControls: true,
                  enableStackDimensions: true,
                  stackDimension: dim,
                  onMetricChanged: (m) => setState(() => metric = m),
                  onStackDimensionChanged: (next) => setState(() => dim = next),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 默认曲线模式：显示双轴对比条，不显示四维堆叠栏
      expect(find.text('左轴 · 总用量'), findsOneWidget);
      expect(find.text('按模型'), findsNothing);

      // 切到堆叠图：显示四维堆叠切换栏，隐藏双轴对比条
      await tester.tap(find.byIcon(Icons.stacked_bar_chart_rounded));
      await tester.pumpAndSettle();
      expect(find.text('左轴 · 总用量'), findsNothing);
      expect(find.text('按渠道'), findsOneWidget);
      expect(find.text('按模型'), findsOneWidget);
      expect(find.text('按项目'), findsOneWidget);
      expect(find.text('按设备'), findsOneWidget);

      // 切到「按模型」：7 个模型收敛为 Top 5 + 「其他」
      await tester.tap(find.text('按模型'));
      await tester.pumpAndSettle();
      expect(find.text('claude-sonnet-4-5'), findsOneWidget);
      expect(find.text('gemini-2.5-pro'), findsOneWidget);
      expect(find.text('其他'), findsOneWidget);
      expect(find.text('qwen3-coder'), findsNothing);

      // 点击图例聚焦后显示「重置」按钮，点击重置可恢复全量
      await tester.tap(find.text('gpt-5.2'));
      await tester.pumpAndSettle();
      expect(find.text('重置'), findsOneWidget);
      await tester.tap(find.text('重置'));
      await tester.pumpAndSettle();
      expect(find.text('重置'), findsNothing);

      // 悬停绘图区检查堆叠读数浮层包含占比百分比
      final plotRect =
          tester.getRect(find.byKey(const Key('usage_trend_plot_area')));
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: Offset.zero);
      addTearDown(gesture.removePointer);
      await gesture.moveTo(plotRect.centerLeft + const Offset(20, 0));
      await tester.pump();
      expect(find.textContaining('%'), findsWidgets);
      await gesture.moveTo(const Offset(2, 2));
      await tester.pump();

      // 切到「按项目」：同名目录自动附加设备名消歧
      await tester.tap(find.text('按项目'));
      await tester.pumpAndSettle();
      expect(find.text('agent-status · Mac-Pro'), findsOneWidget);
      expect(find.text('agent-status · Win-Desk'), findsOneWidget);
      expect(find.text('api'), findsOneWidget);

      // 切到「按设备」
      await tester.tap(find.text('按设备'));
      await tester.pumpAndSettle();
      expect(find.text('Mac-Pro'), findsOneWidget);
      expect(find.text('Win-Desk'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  test(
    'UsageRepository lazily loads and caches non-agent stack dimensions per query scope',
    () async {
      SharedPreferences.setMockInitialValues(const {
        'base_url': 'https://example.test',
        'api_key': 'secret',
        'demo_mode': false,
      });
      final prefs = await SharedPreferences.getInstance();
      final fakeClient = _RecordingStackClient();

      final container = ProviderContainer(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
          usageRepositoryProvider.overrideWith(
            (ref) => UsageRepository(
              ref,
              clientFactory: (_, __) => fakeClient,
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      final repo = container.read(usageRepositoryProvider.notifier);
      await repo.setQuery(const UsageQueryState(preset: UsageRangePreset.day7));

      // 默认首页加载不请求 day_model / day_project / day_machine
      expect(fakeClient.requestedGroupBys, isNot(contains('day_model')));
      expect(fakeClient.requestedGroupBys, isNot(contains('day_project')));
      expect(fakeClient.requestedGroupBys, isNot(contains('day_machine')));

      // 切到按模型堆叠：首次触发 1 次 day_model
      await repo.setActiveStackDimension(UsageTrendStackDimension.model);
      expect(
        fakeClient.requestedGroupBys.where((g) => g == 'day_model').length,
        1,
      );
      expect(
        container
            .read(usageRepositoryProvider)
            .stackTrendFor(UsageTrendStackDimension.model),
        isNotNull,
      );

      // 同范围重复切回按模型：直接命中内存缓存，不发请求
      await repo.setActiveStackDimension(UsageTrendStackDimension.agent);
      await repo.setActiveStackDimension(UsageTrendStackDimension.model);
      expect(
        fakeClient.requestedGroupBys.where((g) => g == 'day_model').length,
        1,
      );

      // 切换时间范围（7d -> 30d）：自动使旧缓存失效并跟刷当前激活的按模型堆叠
      await repo.setQuery(const UsageQueryState(preset: UsageRangePreset.day30));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        fakeClient.requestedGroupBys.where((g) => g == 'day_model').length,
        2,
      );

      // 切到今天（按小时）：自动拉取 hour_model
      await repo.setQuery(const UsageQueryState(preset: UsageRangePreset.today));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        fakeClient.requestedGroupBys.where((g) => g == 'hour_model').length,
        1,
      );

      // 退出堆叠模式后再切时间范围：不再自动请求 day_model
      await repo.setActiveStackDimension(null);
      await repo.setQuery(const UsageQueryState(preset: UsageRangePreset.day7));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        fakeClient.requestedGroupBys.where((g) => g == 'day_model').length,
        2,
      );
    },
  );

  testWidgets(
    'UsagePage demo mode switches all 4 stack dimensions cleanly on 360px phone',
    (tester) async {
      SharedPreferences.setMockInitialValues(const {'demo_mode': true});
      final prefs = await SharedPreferences.getInstance();

      tester.view.physicalSize = const Size(360, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
          child: MaterialApp(
            theme: QingyaTheme.dark(),
            home: const UsagePage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.byIcon(Icons.stacked_bar_chart_rounded),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.byIcon(Icons.stacked_bar_chart_rounded));
      await tester.pumpAndSettle();

      for (final label in ['按模型', '按项目', '按设备', '按渠道']) {
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
    },
  );
}
