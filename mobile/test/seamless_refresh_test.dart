import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/api/rest_client.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/live_refresh_coordinator.dart';
import 'package:qingya/data/repo/sprout_repository.dart';
import 'package:qingya/data/repo/status_repository.dart';
import 'package:qingya/data/repo/usage_repository.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/domain/sprout_garden.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/shell/responsive_layout.dart';
import 'package:qingya/ui/widgets/charts/activity_heatmap_card.dart';
import 'package:qingya/ui/widgets/charts/rhythm_grid_card.dart';
import 'package:qingya/ui/widgets/charts/usage_trend_chart.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:syncfusion_flutter_charts/charts.dart';

class _ControlledUsageClient extends RestClient {
  _ControlledUsageClient()
      : super(baseUrl: 'https://example.test', apiKey: 'k');

  int realUsage = 1000000;
  int summaryCalls = 0;
  int breakdownCalls = 0;
  int gardenCalls = 0;
  Completer<void>? summaryGate;

  UsageMetrics _metrics() => UsageMetrics(
        inputTokens: (realUsage * 0.1).round(),
        outputTokens: (realUsage * 0.05).round(),
        cacheHitTokens: (realUsage * 0.85).round(),
        realUsage: realUsage,
        cacheHitRate: 0.85,
        estimatedCostUsd: realUsage / 1e6 * 0.5,
        eventCount: 10,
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
    summaryCalls++;
    final gate = summaryGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    return UsageSummary(from: from, to: to, metrics: _metrics());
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
    breakdownCalls++;
    return UsageBreakdown(
      from: from,
      to: to,
      groupBy: groupBy,
      groups: [UsageBreakdownGroup(key: 'claude', metrics: _metrics())],
    );
  }

  @override
  Future<SessionHistoryPage> fetchSessionHistory({
    String? query,
    String? machineId,
    String? agent,
    DateTime? from,
    DateTime? to,
    String sort = 'last_at',
    bool rollupSubagents = true,
    int limit = 30,
    int offset = 0,
  }) async {
    return const SessionHistoryPage();
  }

  @override
  Future<SproutGardenSnapshot> fetchSproutGarden({int days = 90}) async {
    gardenCalls++;
    return buildDemoSproutGarden();
  }
}

class _TestStatusRepository extends StatusRepository {
  _TestStatusRepository(super.ref, StatusSnapshot initial) {
    state = initial;
  }

  @override
  Future<void> refresh() async {}

  @override
  Future<void> softRefresh() async {}
}

void main() {
  tearDown(() {
    UiInteractionGate.instance.resetForTest();
  });

  test('UiInteractionGate defers and coalesces commits until interaction settles',
      () async {
    final gate = UiInteractionGate(
      settleDelay: const Duration(milliseconds: 30),
      scrollWatchdog: const Duration(milliseconds: 80),
    );
    final applied = <String>[];

    gate.beginInteraction();
    gate.runWhenIdle('usage', () => applied.add('usage-1'));
    gate.runWhenIdle('usage', () => applied.add('usage-2'));
    gate.runWhenIdle('usage', () => applied.add('usage-3'));
    gate.runWhenIdle('overview', () => applied.add('overview-1'));
    expect(applied, isEmpty);

    gate.endInteraction();
    expect(applied, isEmpty);

    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(applied, ['usage-3', 'overview-1']);

    // 空闲态立即落盘，无额外等待。
    gate.runWhenIdle('usage', () => applied.add('usage-4'));
    expect(applied.last, 'usage-4');
  });

  test('LiveRefreshGate enforces single-flight and trailing catch-up after cooldown',
      () async {
    final gate = LiveRefreshGate(
      debounce: const Duration(milliseconds: 20),
      minInterval: const Duration(milliseconds: 60),
    );
    addTearDown(gate.dispose);

    var runs = 0;
    final inFlight = Completer<void>();

    void runOnce() {
      if (!gate.tryBegin()) return;
      runs++;
      unawaited(() async {
        if (runs == 1) {
          await inFlight.future;
        }
        gate.markCompleted(onPending: runOnce);
      }());
    }

    // 连续触发 5 次只启动 1 次在途刷新。
    for (var i = 0; i < 5; i++) {
      gate.schedule(runOnce);
    }
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(runs, 1);
    expect(gate.isInFlight, isTrue);

    // 在途期间再次到达高频事件，不会发起重叠刷新，而是记为收尾补刷。
    gate.schedule(runOnce);
    gate.schedule(runOnce);
    expect(runs, 1);

    // 放行第一轮：冷却窗口内不立刻补刷，冷却结束后自动补刷一次。
    inFlight.complete();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(runs, 1);

    await Future<void>.delayed(const Duration(milliseconds: 70));
    expect(runs, 2);
  });

  test(
      'StatusRepository decouples usage_updated and deduplicates session_upsert + notification',
      () async {
    SharedPreferences.setMockInitialValues({
      'base_url': 'https://example.test',
      'api_key': 'secret',
      'demo_mode': false,
    });
    final prefs = await SharedPreferences.getInstance();

    final container = ProviderContainer(
      overrides: [
        sharedPrefsProvider.overrideWithValue(prefs),
        statusRepositoryProvider.overrideWith(
          (ref) => _TestStatusRepository(
            ref,
            const StatusSnapshot(connected: true),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    var statusNotifications = 0;
    container.listen<StatusSnapshot>(
      statusRepositoryProvider,
      (_, __) => statusNotifications++,
    );

    final statusRepo = container.read(statusRepositoryProvider.notifier);

    // usage_updated 只推进独立信号，不触发 StatusSnapshot 重建。
    statusRepo.handleWsEvent('usage_updated', {
      'machine_id': 'm1',
      'agents': ['claude'],
      'accepted': 3,
    });
    statusRepo.handleWsEvent('usage_updated', {
      'machine_id': 'm1',
      'agents': ['claude'],
      'accepted': 2,
    });
    expect(statusNotifications, 0);
    expect(container.read(usageUpdateSignalProvider).seq, 2);

    // 服务端连续广播相同会话的 session_upsert + notification，应合并为一次状态写入。
    final nowIso = DateTime.now().toUtc().toIso8601String();
    statusRepo.handleWsEvent('session_upsert', {
      'machine_id': 'm1',
      'agent': 'claude',
      'session_id': 's1',
      'display_name': 'repo',
      'state': 'working',
      'message': '分析性能',
      'updated_at': nowIso,
    });
    expect(statusNotifications, 1);

    statusRepo.handleWsEvent('notification', {
      'machine_id': 'm1',
      'agent': 'claude',
      'session_id': 's1',
      'display_name': 'repo',
      'state': 'working',
      'message': '分析性能',
      'at': nowIso,
    });
    expect(statusNotifications, 1);
  });

  test(
      'UsageRepository prevents overlapping silent refreshes, skips identical diffs, and waits when interacting',
      () async {
    SharedPreferences.setMockInitialValues({
      'base_url': 'https://example.test',
      'api_key': 'secret',
      'demo_mode': false,
    });
    final prefs = await SharedPreferences.getInstance();
    final fakeClient = _ControlledUsageClient();

    final container = ProviderContainer(
      overrides: [
        sharedPrefsProvider.overrideWithValue(prefs),
        statusRepositoryProvider.overrideWith(
          (ref) => _TestStatusRepository(
            ref,
            const StatusSnapshot(connected: true),
          ),
        ),
        usageRepositoryProvider.overrideWith(
          (ref) => UsageRepository(
            ref,
            clientFactory: (_, __) => fakeClient,
            liveDebounce: const Duration(milliseconds: 20),
            liveMinInterval: const Duration(milliseconds: 50),
            fallbackPollInterval: const Duration(minutes: 10),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final repo = container.read(usageRepositoryProvider.notifier);
    await repo.refresh(forceNetwork: true);
    repo.setPageVisible(true);

    var stateChanges = 0;
    container.listen<UsageSnapshot>(
      usageRepositoryProvider,
      (_, __) => stateChanges++,
    );

    // 数据未变化时，静默刷新不触发任何界面状态写入。
    await repo.refresh(silent: true);
    expect(stateChanges, 0);

    // 交互期间静默刷新拉取到新数据时，先暂存不打断界面，待交互结束后无感落盘。
    fakeClient.realUsage = 2200000;
    UiInteractionGate.instance.beginInteraction();
    await repo.refresh(silent: true);
    expect(stateChanges, 0);
    expect(
      container.read(usageRepositoryProvider).summary?.metrics.realUsage,
      1000000,
    );

    UiInteractionGate.instance.endInteraction();
    await Future<void>.delayed(const Duration(milliseconds: 180));
    expect(stateChanges, 1);
    expect(
      container.read(usageRepositoryProvider).summary?.metrics.realUsage,
      2200000,
    );

    // 在途防重叠：第一轮请求挂起期间连续触发多次静默刷新，不会叠加并发请求。
    final callsBeforeFlight = fakeClient.summaryCalls;
    final gate = Completer<void>();
    fakeClient.summaryGate = gate;
    fakeClient.realUsage = 3000000;

    final firstFlight = repo.refresh(silent: true);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final secondIgnored = repo.refresh(silent: true);
    repo.onUsageUpdated(machineId: 'm1', agents: const ['claude']);
    await secondIgnored;
    expect(fakeClient.summaryCalls, callsBeforeFlight + 1);

    gate.complete();
    await firstFlight;
  });

  test('SproutGardenNotifier throttles burst usage_updated signals', () async {
    SharedPreferences.setMockInitialValues({
      'base_url': 'https://example.test',
      'api_key': 'secret',
      'demo_mode': false,
      'island_sprout_enabled': true,
    });
    final prefs = await SharedPreferences.getInstance();
    final fakeClient = _ControlledUsageClient();

    final container = ProviderContainer(
      overrides: [
        sharedPrefsProvider.overrideWithValue(prefs),
        statusRepositoryProvider.overrideWith(
          (ref) => _TestStatusRepository(
            ref,
            const StatusSnapshot(connected: true),
          ),
        ),
        sproutGardenProvider.overrideWith(
          (ref) => SproutGardenNotifier(
            ref,
            clientFactory: (_, __) => fakeClient,
            liveDebounce: const Duration(milliseconds: 25),
            visibleMinInterval: const Duration(milliseconds: 120),
            hiddenMinInterval: const Duration(milliseconds: 240),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final notifier = container.read(sproutGardenProvider.notifier);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(fakeClient.gardenCalls, 1);

    // 连续推送 6 次用量更新，隐藏态应合并受冷却约束，不会立刻连续请求 6 次。
    for (var i = 0; i < 6; i++) {
      notifier.onUsageUpdated();
    }
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(fakeClient.gardenCalls, 1);

    // 切入温室可见态时立刻补齐一次。
    notifier.setPageVisible(true);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(fakeClient.gardenCalls, 2);
  });

  testWidgets(
      'ShellFreezeConsumer skips hidden tab rebuilds and preserves scroll offset',
      (tester) async {
    final counterProvider = StateProvider<int>((ref) => 0);
    final scrollCtrl = ScrollController();
    addTearDown(scrollCtrl.dispose);

    var tab0Builds = 0;
    var tab1Builds = 0;
    var activeTab = 0;

    late StateSetter setHostState;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) {
              setHostState = setState;
              return Stack(
                children: [
                  Offstage(
                    offstage: activeTab != 0,
                    child: ShellBranchScope(
                      visible: activeTab == 0,
                      child: ShellFreezeConsumer(
                        builder: (context, ref) {
                          tab0Builds++;
                          final count = ref.watch(counterProvider);
                          return ListView.builder(
                            controller: scrollCtrl,
                            itemCount: 30,
                            itemBuilder: (_, i) => SizedBox(
                              height: 60,
                              child: Text('tab0-$count-item-$i'),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                  Offstage(
                    offstage: activeTab != 1,
                    child: ShellBranchScope(
                      visible: activeTab == 1,
                      child: ShellFreezeConsumer(
                        builder: (context, ref) {
                          tab1Builds++;
                          final count = ref.watch(counterProvider);
                          return Center(child: Text('tab1-$count'));
                        },
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );

    final container = ProviderScope.containerOf(
      tester.element(find.byType(MaterialApp)),
    );

    scrollCtrl.jumpTo(150);
    await tester.pump();
    expect(tab0Builds, 1);
    expect(scrollCtrl.offset, 150);

    // 切换到页签 1，页签 0 隐藏冻结。
    setHostState(() => activeTab = 1);
    await tester.pump();
    final buildsAfterHide = tab0Builds;

    // 后台连续发生 8 次高频状态更新：页签 0 零重建，页签 1 正常刷新。
    for (var i = 1; i <= 8; i++) {
      container.read(counterProvider.notifier).state = i;
      await tester.pump();
    }
    expect(tab0Builds, buildsAfterHide);
    expect(tab1Builds, greaterThanOrEqualTo(9));
    expect(find.text('tab1-8'), findsOneWidget);

    // 切回页签 0：立刻同步最新数据，且原滚动位置 150 完整保留。
    setHostState(() => activeTab = 0);
    await tester.pump();
    expect(tab0Builds, buildsAfterHide + 1);
    expect(scrollCtrl.offset, 150);
    expect(find.textContaining('tab0-8-item-'), findsWidgets);
  });

  testWidgets(
      'UsageTrendChartCard disables chart re-animation on live in-place updates',
      (tester) async {
    List<UsageTrendPoint> makePoints(int scale, {bool sevenDays = false}) {
      if (sevenDays) {
        return [
          for (var i = 1; i <= 7; i++)
            UsageTrendPoint(
              label: '12-0$i',
              title: '2026-12-0$i',
              metrics: UsageMetrics(realUsage: i * scale, eventCount: i),
            ),
        ];
      }
      return [
        for (var i = 0; i < 3; i++)
          UsageTrendPoint(
            label: '0$i:00',
            title: '0$i:00',
            metrics: UsageMetrics(realUsage: (i + 1) * scale, eventCount: 2),
          ),
      ];
    }

    double currentSeriesAnim() {
      final chart = tester.widget<SfCartesianChart>(find.byType(SfCartesianChart));
      return chart.series.first.animationDuration;
    }

    await tester.pumpWidget(
      MaterialApp(
        theme: QingyaTheme.dark(),
        home: Scaffold(
          body: UsageTrendChartCard(
            title: '今日趋势',
            points: makePoints(1000),
            height: 220,
          ),
        ),
      ),
    );
    expect(currentSeriesAnim(), 360);
    await tester.pump();

    // 同时间窗静默更新数值：不重播 360ms 动画。
    await tester.pumpWidget(
      MaterialApp(
        theme: QingyaTheme.dark(),
        home: Scaffold(
          body: UsageTrendChartCard(
            title: '今日趋势',
            points: makePoints(2500),
            height: 220,
          ),
        ),
      ),
    );
    expect(currentSeriesAnim(), 0);
    await tester.pump();

    // 切换到 7 天新时间窗：恢复入场过渡动画。
    await tester.pumpWidget(
      MaterialApp(
        theme: QingyaTheme.dark(),
        home: Scaffold(
          body: UsageTrendChartCard(
            title: '消耗趋势',
            points: makePoints(2500, sevenDays: true),
            height: 220,
          ),
        ),
      ),
    );
    expect(currentSeriesAnim(), 360);
    await tester.pumpAndSettle();
  });

  testWidgets(
      'ActivityHeatmapCard and RhythmGridCard render desktop matrices with CustomPaint without per-cell Tooltip explosion',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final now = DateTime.now();
    final todayKey =
        '${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
    final hourKey = '${todayKey}T10';
    const sampleMetrics = UsageMetrics(
      inputTokens: 10000,
      outputTokens: 2000,
      cacheHitTokens: 80000,
      realUsage: 92000,
      estimatedCostUsd: 0.42,
      eventCount: 5,
      priced: true,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: QingyaTheme.dark(),
        home: Scaffold(
          body: Row(
            children: [
              Expanded(
                child: ActivityHeatmapCard(
                  isDesktop: true,
                  data: UsageBreakdown(
                    from: now.subtract(const Duration(days: 7)),
                    to: now,
                    groupBy: 'day',
                    groups: [
                      UsageBreakdownGroup(key: todayKey, metrics: sampleMetrics),
                    ],
                  ),
                ),
              ),
              Expanded(
                child: RhythmGridCard(
                  isDesktop: true,
                  hourlyData: UsageBreakdown(
                    from: now.subtract(const Duration(days: 7)),
                    to: now,
                    groupBy: 'hour',
                    groups: [
                      UsageBreakdownGroup(key: hourKey, metrics: sampleMetrics),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 桌面 24×7 + 7×24 矩阵不再产生 300+ 个独立 Tooltip 或 AnimatedContainer。
    expect(
      find.descendant(
        of: find.byType(ActivityHeatmapCard),
        matching: find.byType(Tooltip),
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: find.byType(ActivityHeatmapCard),
        matching: find.byType(AnimatedContainer),
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: find.byType(RhythmGridCard),
        matching: find.byType(Tooltip),
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: find.byType(ActivityHeatmapCard),
        matching: find.byType(CustomPaint),
      ),
      findsWidgets,
    );
    expect(
      find.descendant(
        of: find.byType(RhythmGridCard),
        matching: find.byType(CustomPaint),
      ),
      findsWidgets,
    );
  });
}
