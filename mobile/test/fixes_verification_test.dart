import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/desktop/desktop_platform.dart';
import 'package:qingya/data/desktop/island_models.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/history_repository.dart';
import 'package:qingya/data/repo/status_repository.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/desktop/island_bar.dart';
import 'package:qingya/ui/pages/session_detail_page.dart';
import 'package:qingya/ui/pages/settings_page.dart';
import 'package:qingya/ui/widgets/charts/movers_comparison_card.dart';
import 'package:qingya/ui/widgets/charts/multi_dim_ranking_grid.dart';
import 'package:qingya/ui/widgets/charts/token_composition_bar.dart';
import 'package:qingya/ui/widgets/charts/usage_trend_chart.dart';
import 'package:qingya/ui/widgets/common/glass_surface.dart';
import 'package:qingya/ui/widgets/common/liquid_nav_bar.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:syncfusion_flutter_charts/charts.dart';

void main() {
  test('sessionStateSignature detects working -> done with unchanged length', () {
    const working = [
      Session(
        machineId: 'm1',
        agent: 'claude',
        sessionId: 's1',
        displayName: 'proj',
        state: SessionState.working,
        message: 'building',
      ),
    ];
    final done = [working.first.copyWith(state: SessionState.done)];

    expect(working.length, equals(done.length));
    expect(
      sessionStateSignature(working),
      isNot(equals(sessionStateSignature(done))),
    );
  });

  test('UsageMetrics.effectiveCacheHitRate falls back to component counters', () {
    const explicit = UsageMetrics(
      inputTokens: 100,
      cacheHitTokens: 900,
      cacheHitRate: 0.85,
    );
    expect(explicit.effectiveCacheHitRate, 0.85);

    const derived = UsageMetrics(
      inputTokens: 100,
      cacheWriteTokens: 100,
      cacheHitTokens: 800,
    );
    expect(derived.effectiveCacheHitRate, closeTo(0.8, 1e-9));

    const empty = UsageMetrics(outputTokens: 500);
    expect(empty.effectiveCacheHitRate, isNull);
  });

  testWidgets(
    'Windows Dynamic Island slim strip and all phases render cleanly',
    (tester) async {
      expect(kIslandStripHeight, lessThanOrEqualTo(12));
      expect(kIslandStripWidth, lessThanOrEqualTo(110));

      const sample = Session(
        machineId: 'm1',
        machineName: 'ThinkPad-X1',
        agent: 'claude',
        sessionId: 's1',
        displayName: 'agent-status',
        state: SessionState.confirm,
        message: '请确认执行迁移任务',
      );

      for (final phase in [
        IslandPhase.strip,
        IslandPhase.hover,
        IslandPhase.card,
      ]) {
        final vm = IslandViewModel.fromSessions(
          const [sample],
          phase: phase,
          pinned: phase == IslandPhase.card,
          connected: true,
          onlineMachines: 2,
          workingSessions: 1,
          todayTokens: 12500000,
          todayCostUsd: 3.45,
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: QingyaTheme.dark(),
            home: Scaffold(
              body: Center(
                child: IslandSurface(
                  viewModel: vm,
                  onOpenSession: (_) {},
                  onOpenMain: () {},
                  onCollapse: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull);
      }

      final announceVm = IslandViewModel.fromSessions(
        const [sample],
        phase: IslandPhase.card,
        announcement: IslandAnnouncement.fromSession(sample),
        connected: true,
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.dark(),
          home: Scaffold(
            body: Center(
              child: IslandSurface(
                viewModel: announceVm,
                onOpenSession: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('需确认'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'SessionDetailPage and TokenCompositionCard surface cache hit rate',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues(const {});
      final prefs = await SharedPreferences.getInstance();

      const key = SessionUsageKey(
        machineId: 'm1',
        agent: 'claude',
        sessionId: 's1',
      );
      const metrics = UsageMetrics(
        inputTokens: 50000,
        outputTokens: 12000,
        cacheWriteTokens: 4000,
        cacheHitTokens: 946000,
        realUsage: 1012000,
        cacheHitRate: 0.946,
        estimatedCostUsd: 0.48,
        eventCount: 12,
        priced: true,
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPrefsProvider.overrideWithValue(prefs),
            sessionUsageProvider(key).overrideWith(
              (ref) async => const SessionUsageData(
                machineId: 'm1',
                agent: 'claude',
                sessionId: 's1',
                summary: metrics,
              ),
            ),
            sessionHistoryProvider(key).overrideWith((ref) async => const []),
          ],
          child: MaterialApp(
            theme: QingyaTheme.light(),
            home: const SessionDetailPage(
              machineId: 'm1',
              agent: 'claude',
              sessionId: 's1',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('缓存命中率'), findsOneWidget);
      expect(find.text('94.6%'), findsWidgets);
      expect(find.byType(TokenCompositionCard), findsOneWidget);
    },
  );

  testWidgets(
    'Mobile usage ranking & movers cards render long model names cleanly',
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const longModel = 'claude-sonnet-4-5-20250929';
      const secondModel = 'gemini-2.5-pro-preview-06-05';
      const groups = [
        UsageBreakdownGroup(
          key: longModel,
          metrics: UsageMetrics(
            realUsage: 8400000,
            estimatedCostUsd: 3.12,
            eventCount: 40,
            cacheHitRate: 0.93,
            priced: true,
          ),
        ),
        UsageBreakdownGroup(
          key: secondModel,
          metrics: UsageMetrics(
            realUsage: 4200000,
            estimatedCostUsd: 1.54,
            eventCount: 22,
            cacheHitRate: 0.88,
            priced: true,
          ),
        ),
      ];
      const prevGroups = [
        UsageBreakdownGroup(
          key: longModel,
          metrics: UsageMetrics(realUsage: 4100000, eventCount: 20),
        ),
        UsageBreakdownGroup(
          key: secondModel,
          metrics: UsageMetrics(realUsage: 6000000, eventCount: 30),
        ),
      ];
      final now = DateTime.now();

      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.light(),
          home: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  const MultiDimRankingGrid(
                    metric: UsageTrendMetric.tokens,
                    modelGroups: groups,
                    agentGroups: [],
                    projectGroups: [],
                    machineGroups: [],
                  ),
                  const SizedBox(height: 14),
                  MoversComparisonCard(
                    current: UsageBreakdown(
                      from: now.subtract(const Duration(days: 7)),
                      to: now,
                      groupBy: 'model',
                      groups: groups,
                    ),
                    previous: UsageBreakdown(
                      from: now.subtract(const Duration(days: 14)),
                      to: now.subtract(const Duration(days: 7)),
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

      expect(find.text(longModel), findsNWidgets(2));
      expect(find.text(secondModel), findsNWidgets(2));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Mobile adaptive sheet renders on root navigator above bottom nav bar',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var applied = false;
      var navTapped = false;

      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.light(),
          home: Scaffold(
            body: Stack(
              children: [
                Positioned.fill(
                  child: Navigator(
                    onGenerateRoute: (_) => MaterialPageRoute<void>(
                      builder: (branchCtx) => Center(
                        child: FilledButton(
                          onPressed: () {
                            showQingyaAdaptiveSheet<void>(
                              context: branchCtx,
                              builder: (sheetCtx) => Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  20,
                                  16,
                                  20,
                                  20,
                                ),
                                child: FilledButton(
                                  onPressed: () {
                                    applied = true;
                                    Navigator.of(sheetCtx).pop();
                                  },
                                  child: const Text('确认应用'),
                                ),
                              ),
                            );
                          },
                          child: const Text('打开筛选'),
                        ),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: LiquidGlassNavBar(
                    currentIndex: 0,
                    onTap: (_) => navTapped = true,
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
      );
      await tester.pumpAndSettle();

      // Verify compact nav height
      final navBox = tester.getSize(find.byType(LiquidGlassNavBar));
      expect(navBox.height, lessThan(70));

      await tester.tap(find.text('打开筛选'));
      await tester.pumpAndSettle();

      // Tapping the bottom button inside the sheet must hit the sheet, NOT the nav bar underneath
      await tester.tap(find.text('确认应用'));
      await tester.pumpAndSettle();

      expect(applied, isTrue);
      expect(navTapped, isFalse);
    },
  );

  test(
    'AppSettings granular notification policy respects master, scope, and DND',
    () {
      const base = AppSettings(
        notifyEnabled: true,
        notifyConfirmLevel: NotificationLevel.alert,
        notifyWorkingLevel: NotificationLevel.silent,
        notifyDoneLevel: NotificationLevel.alert,
        notifyMutedMachines: ['m-muted'],
        notifyMutedAgents: ['codex'],
        notifyDndEnabled: true,
        notifyDndStartMinute: 23 * 60,
        notifyDndEndMinute: 8 * 60,
        notifyDndAllowConfirm: true,
      );

      // Turning off one state does not affect master switch
      final workingOff = base.copyWith(notifyWorkingLevel: NotificationLevel.off);
      expect(workingOff.notifyEnabled, isTrue);
      expect(workingOff.notifyConfirmLevel, NotificationLevel.alert);
      expect(workingOff.notifyDoneLevel, NotificationLevel.alert);

      // Turning master switch off preserves child levels
      final paused = workingOff.copyWith(notifyEnabled: false);
      expect(paused.notifyEnabled, isFalse);
      expect(paused.notifyConfirmLevel, NotificationLevel.alert);
      expect(
        paused.effectiveNotificationLevel(
          state: SessionState.confirm,
          machineId: 'm1',
          agent: 'claude',
          now: DateTime(2026, 12, 6, 10, 0),
        ),
        NotificationLevel.off,
      );

      // Daytime: per-state levels & scope filters apply
      final day = DateTime(2026, 12, 6, 10, 30);
      expect(
        base.effectiveNotificationLevel(
          state: SessionState.working,
          machineId: 'm1',
          agent: 'claude',
          now: day,
        ),
        NotificationLevel.silent,
      );
      expect(
        base.effectiveNotificationLevel(
          state: SessionState.done,
          machineId: 'm-muted',
          agent: 'claude',
          now: day,
        ),
        NotificationLevel.off,
      );
      expect(
        base.effectiveNotificationLevel(
          state: SessionState.done,
          machineId: 'm1',
          agent: 'Codex',
          now: day,
        ),
        NotificationLevel.off,
      );

      // Quiet hours across midnight (23:30 and 07:30)
      final lateNight = DateTime(2026, 12, 6, 23, 30);
      final earlyMorning = DateTime(2026, 12, 7, 7, 30);
      expect(base.isInQuietHours(lateNight), isTrue);
      expect(base.isInQuietHours(earlyMorning), isTrue);
      expect(base.isInQuietHours(day), isFalse);
      expect(
        base.effectiveNotificationLevel(
          state: SessionState.done,
          machineId: 'm1',
          agent: 'claude',
          now: lateNight,
        ),
        NotificationLevel.off,
      );
      expect(
        base.effectiveNotificationLevel(
          state: SessionState.confirm,
          machineId: 'm1',
          agent: 'claude',
          now: lateNight,
        ),
        NotificationLevel.alert,
      );
      expect(
        base.copyWith(notifyDndAllowConfirm: false).effectiveNotificationLevel(
              state: SessionState.confirm,
              machineId: 'm1',
              agent: 'claude',
              now: lateNight,
            ),
        NotificationLevel.off,
      );
    },
  );

  test('SettingsStore migrates legacy flags and persists granular notification prefs', () async {
    SharedPreferences.setMockInitialValues(const {
      'notify_confirm': true,
      'notify_working': false,
      'notify_done': true,
    });
    final prefs = await SharedPreferences.getInstance();
    final store = SettingsStore(prefs);
    expect(store.state.notifyEnabled, isTrue);
    expect(store.state.notifyConfirmLevel, NotificationLevel.alert);
    expect(store.state.notifyWorkingLevel, NotificationLevel.off);
    expect(store.state.notifyDoneLevel, NotificationLevel.alert);

    await store.save(
      store.state.copyWith(
        notifyEnabled: false,
        notifyDoneLevel: NotificationLevel.silent,
        notifyMutedMachines: const ['m-office'],
        notifyMutedAgents: const ['Codex'],
        notifyMuteInForeground: false,
        notifyDndEnabled: true,
        notifyDndStartMinute: 22 * 60 + 30,
        notifyDndEndMinute: 7 * 60,
        notifyDndAllowConfirm: false,
      ),
    );

    final reloaded = SettingsStore(prefs);
    expect(reloaded.state.notifyEnabled, isFalse);
    expect(reloaded.state.notifyConfirmLevel, NotificationLevel.alert);
    expect(reloaded.state.notifyDoneLevel, NotificationLevel.silent);
    expect(reloaded.state.notifyMutedMachines, ['m-office']);
    expect(reloaded.state.notifyMutedAgents, ['codex']);
    expect(reloaded.state.notifyMuteInForeground, isFalse);
    expect(reloaded.state.notifyDndEnabled, isTrue);
    expect(reloaded.state.notifyDndStartMinute, 22 * 60 + 30);
    expect(reloaded.state.notifyDndEndMinute, 7 * 60);
    expect(reloaded.state.notifyDndAllowConfirm, isFalse);
  });

  testWidgets(
    'SettingsPage keeps master notification toggle on when disabling a single state',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues(const {'demo_mode': true});
      final prefs = await SharedPreferences.getInstance();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
          child: MaterialApp(
            theme: QingyaTheme.light(),
            home: const SettingsPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 手机端设置主页先呈现 4 组入口，点击「通知提醒」进入二级子页后再调整各状态挡位
      expect(find.text('连接与服务'), findsOneWidget);
      expect(find.text('通知提醒'), findsOneWidget);
      expect(find.text('外观与显示'), findsOneWidget);
      expect(find.text('关于与更新'), findsOneWidget);

      await tester.tap(find.text('通知提醒'));
      await tester.pumpAndSettle();

      expect(find.text('接收通知'), findsOneWidget);

      // Master switch starts enabled; tap the second '关闭' (for 工作中)
      final offButtons = find.text('关闭');
      expect(offButtons, findsNWidgets(3));
      await tester.tap(offButtons.at(1));
      await tester.pumpAndSettle();

      final masterSwitch = tester.widget<Switch>(
        find.descendant(
          of: find.ancestor(
            of: find.text('接收通知'),
            matching: find.byType(Row),
          ),
          matching: find.byType(Switch),
        ).first,
      );
      expect(masterSwitch.value, isTrue);
      expect(find.text('设备范围'), findsOneWidget);
      expect(find.text('渠道范围'), findsOneWidget);
      expect(find.text('免打扰时段'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'SessionDetailPage context chart overlays cache hit rate with single tooltip and no anomaly pill list',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues(const {});
      final prefs = await SharedPreferences.getInstance();

      const key = SessionUsageKey(
        machineId: 'm1',
        agent: 'antigravity',
        sessionId: 's-ctx',
      );
      final baseAt = DateTime(2026, 12, 11, 15, 50);
      const metrics = UsageMetrics(
        inputTokens: 42000,
        outputTokens: 8000,
        cacheWriteTokens: 10000,
        cacheHitTokens: 460000,
        realUsage: 520000,
        cacheHitRate: 0.90,
        eventCount: 4,
        priced: true,
      );
      final trace = [
        SessionContextPoint(
          at: baseAt,
          contextTokens: 120000,
          cacheHitRate: 0.96,
        ),
        SessionContextPoint(
          at: baseAt.add(const Duration(minutes: 2)),
          contextTokens: 320000,
          cacheHitRate: 1.0,
        ),
        SessionContextPoint(
          at: baseAt.add(const Duration(minutes: 5)),
          contextTokens: 31500,
          cacheHitRate: 0.0,
          cacheAnomaly: true,
          prevCacheRate: 1.0,
          anomalyReason: '100% → 0%（新增未命中 31.5K）',
        ),
        SessionContextPoint(
          at: baseAt.add(const Duration(minutes: 7)),
          contextTokens: 84000,
          cacheHitRate: 0.88,
        ),
      ];

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPrefsProvider.overrideWithValue(prefs),
            sessionUsageProvider(key).overrideWith(
              (ref) async => SessionUsageData(
                machineId: 'm1',
                agent: 'antigravity',
                sessionId: 's-ctx',
                summary: metrics,
                series: const [
                  SessionUsagePoint(bucket: '15:50', metrics: metrics),
                ],
                contextTrace: trace,
                cacheAnomalyCount: 1,
              ),
            ),
            sessionHistoryProvider(key).overrideWith((ref) async => const []),
          ],
          child: MaterialApp(
            theme: QingyaTheme.dark(),
            home: const SessionDetailPage(
              machineId: 'm1',
              agent: 'antigravity',
              sessionId: 's-ctx',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 切到「上下文」页签查看上下文增长轨迹
      await tester.tap(find.text('上下文'));
      await tester.pumpAndSettle();

      expect(find.text('上下文增长轨迹'), findsOneWidget);
      expect(find.text('检测到 1 次缓存命中异常回落'), findsOneWidget);
      // 底部红色文字列表已移除
      expect(
        find.text('#3 31.5k · 100% → 0%（新增未命中 31.5K）'),
        findsNothing,
      );

      final chart = tester.widget<SfCartesianChart>(
        find.byType(SfCartesianChart),
      );
      // 单一合并浮窗模式，杜绝多序列叠加产生双浮窗
      expect(
        chart.trackballBehavior?.tooltipDisplayMode,
        TrackballDisplayMode.groupAllPoints,
      );
      // 右侧独立 0%–100% 缓存命中轴
      expect(chart.axes.length, 1);
      final cacheAxis = chart.axes.single as NumericAxis;
      expect(cacheAxis.name, 'cacheHitAxis');
      expect(cacheAxis.opposedPosition, isTrue);

      // 序列顺序：上下文面积曲线 + 缓存命中折线 + 异常回落红色散点（禁用独立 trackball）
      expect(chart.series.length, 3);
      expect(chart.series[0].name, '上下文');
      expect(chart.series[1].name, '缓存命中');
      final anomalySeries = chart.series[2] as ScatterSeries;
      expect(anomalySeries.name, '缓存回落');
      expect(anomalySeries.yAxisName, 'cacheHitAxis');
      expect(anomalySeries.enableTrackball, isFalse);
      expect(anomalySeries.enableTooltip, isFalse);

      // 在第 3 个点（异常回落点）直接触发 trackball，验证弹出且仅弹出 1 个合并浮窗
      chart.trackballBehavior!.showByIndex(2);
      await tester.pump();
      expect(find.text('上下文 31.5k'), findsOneWidget);
      expect(find.text('缓存命中 0.0%'), findsOneWidget);
      expect(find.text('回落：100% → 0%（新增未命中 31.5K）'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
