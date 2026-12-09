import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/usage_repository.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/pages/home_page.dart';
import 'package:qingya/ui/pages/request_records_page.dart';
import 'package:qingya/ui/pages/settings_page.dart';
import 'package:qingya/ui/widgets/charts/activity_heatmap_card.dart';
import 'package:qingya/ui/widgets/charts/rhythm_grid_card.dart';
import 'package:qingya/ui/widgets/charts/usage_trend_chart.dart';
import 'package:qingya/ui/widgets/common/dashboard_card.dart';
import 'package:qingya/ui/widgets/upgrade_progress_card.dart';
import 'package:shared_preferences/shared_preferences.dart';

List<UsageTrendPoint> _sampleTrendPoints() {
  return [
    for (var h = 8; h <= 16; h++)
      UsageTrendPoint(
        label: '${h.toString().padLeft(2, '0')}:00',
        title: '12-07 ${h.toString().padLeft(2, '0')}:00',
        metrics: UsageMetrics(
          realUsage: (h - 7) * 18500000,
          estimatedCostUsd: (h - 7) * 2.45,
          eventCount: (h - 7) * 12,
          cacheHitRate: 0.86,
          avgTps: 65.4 + (h - 8) * 9.5,
          peakTps: 142.8,
          tpsMode: 'stream',
          tpsCount: 18,
          avgTtftMs: 740 + (h - 8) * 110,
          ttftCount: 18,
        ),
      ),
  ];
}

UsageBreakdown _sampleRhythmData() {
  // 2026-12-02 是周三（weekday index = 2），填充多个时刻以便测试节律热力图。
  return const UsageBreakdown(
    from: null,
    to: null,
    groupBy: 'hour',
    groups: [
      UsageBreakdownGroup(
        key: '2026-12-02T08',
        metrics: UsageMetrics(realUsage: 1200000, eventCount: 14),
      ),
      UsageBreakdownGroup(
        key: '2026-12-02T10',
        metrics: UsageMetrics(realUsage: 2600000, eventCount: 21),
      ),
      UsageBreakdownGroup(
        key: '2026-12-04T14',
        metrics: UsageMetrics(realUsage: 1900000, eventCount: 16),
      ),
    ],
  );
}

void main() {
  testWidgets(
      'UsageTrendChartCard adapts header cleanly on 360px phone with 1.25x text scale',
      (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    for (final (metric, subtitle) in const [
      (UsageTrendMetric.tps, '生成速度（tok/s）'),
      (UsageTrendMetric.ttft, '首字延时（TTFT）'),
      (UsageTrendMetric.tokens, null),
    ]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.light(),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(1.25),
            ),
            child: child!,
          ),
          home: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: UsageTrendChartCard(
                title: '按小时趋势',
                subtitle: subtitle,
                points: _sampleTrendPoints(),
                height: 220,
                metric: metric,
                showMetricTabs: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull, reason: 'overflow on $metric');
      expect(find.text('按小时趋势'), findsOneWidget);
      expect(find.textContaining('峰值'), findsOneWidget);

      // 标题不应被右侧控件挤压成极窄条。
      final titleBox = tester.getSize(find.text('按小时趋势'));
      expect(titleBox.width, greaterThan(60), reason: 'title crushed on $metric');
    }
  });

  testWidgets(
      'RhythmGridCard on 360px phone renders circadian dial with preview-then-drill touch interaction',
      (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    (int, int)? drilledCell;
    int? drilledWeekday;
    int? drilledHour;

    await tester.pumpWidget(
      MaterialApp(
        theme: QingyaTheme.light(),
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: RhythmGridCard(
              hourlyData: _sampleRhythmData(),
              isDesktop: false,
              onSelectCell: (d, h) => drilledCell = (d, h),
              onSelectWeekday: (d) => drilledWeekday = d,
              onSelectHour: (h) => drilledHour = h,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('点选星盘或星期预览 · 再次点击下钻'), findsOneWidget);
    expect(find.text('晨露早起'), findsOneWidget);
    expect(find.text('晨露'), findsOneWidget);
    expect(find.text('晴午'), findsOneWidget);

    // 1. 首次轻点星期「三」只展示预览条，不误触直接弹抽屉。
    await tester.tap(find.byKey(const ValueKey('rhythm_weekday_2')));
    await tester.pumpAndSettle();
    expect(drilledWeekday, isNull);
    expect(find.textContaining('每周三'), findsOneWidget);
    expect(find.text('查看详情 ›'), findsOneWidget);

    // 点击「查看详情 ›」后才进入抽屉。
    await tester.tap(find.text('查看详情 ›'));
    await tester.pumpAndSettle();
    expect(drilledWeekday, 2);

    // 2. 首次轻点「晨露」时段仅预览，再次轻点钻取该时段峰值小时（10:00）。
    final morningPhase = find.byKey(const ValueKey('rhythm_phase_0'));
    await tester.tap(morningPhase);
    await tester.pumpAndSettle();
    expect(drilledHour, isNull);
    expect(find.textContaining('晨露 06–11'), findsOneWidget);

    await tester.tap(morningPhase);
    await tester.pumpAndSettle();
    expect(drilledHour, 10);

    // 3. 首次轻点昼夜星盘环带仅预览该(星期, 小时)，再次轻点同位置才进入抽屉。
    final dialFinder = find.byKey(const ValueKey('rhythm_circadian_dial'));
    final dialRect = tester.getRect(dialFinder);
    final dialR = dialRect.shortestSide / 2 - 18.0;
    final midRingOffset = ((dialR - 4.0) + dialR * 0.43) / 2;
    // 星盘正上方对应 12:00 弧段。
    final noonRingPoint =
        Offset(dialRect.center.dx, dialRect.center.dy - midRingOffset);

    await tester.tapAt(noonRingPoint);
    await tester.pumpAndSettle();
    expect(drilledCell, isNull);
    expect(find.textContaining('12:00（晴午）'), findsOneWidget);

    await tester.tapAt(noonRingPoint);
    await tester.pumpAndSettle();
    expect(drilledCell, isNotNull);
    expect(drilledCell!.$2, 12);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'ActivityHeatmapCard renders five-stage sprouts cleanly on 360px phone across presets',
      (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    String dayKey(int ago) {
      final d = today.subtract(Duration(days: ago));
      return '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    }

    final breakdown = UsageBreakdown(
      from: today.subtract(const Duration(days: 84)),
      to: today,
      groupBy: 'day',
      groups: [
        UsageBreakdownGroup(
          key: dayKey(0),
          metrics: const UsageMetrics(realUsage: 1000000, estimatedCostUsd: 0.5, priced: true),
        ),
        UsageBreakdownGroup(
          key: dayKey(1),
          metrics: const UsageMetrics(realUsage: 500000, estimatedCostUsd: 0.25, priced: true),
        ),
        UsageBreakdownGroup(
          key: dayKey(2),
          metrics: const UsageMetrics(realUsage: 200000, estimatedCostUsd: 0.1, priced: true),
        ),
        UsageBreakdownGroup(
          key: dayKey(3),
          metrics: const UsageMetrics(realUsage: 50000, estimatedCostUsd: 0.03, priced: true),
        ),
      ],
    );

    for (final theme in [
      QingyaTheme.dark(),
      QingyaTheme.light(),
      QingyaTheme.dark(preset: AppColorPreset.warm),
    ]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: ActivityHeatmapCard(
                data: breakdown,
                isDesktop: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('活跃日历'), findsOneWidget);
      expect(find.text('活跃 4 天'), findsOneWidget);
      expect(find.text('连续 4 天'), findsOneWidget);
      expect(find.text('休眠'), findsOneWidget);
      expect(find.text('初绽'), findsOneWidget);
    }
  });

  testWidgets('Upgrade progress cards fit cleanly on 360px phone with 1.25x text scale',
      (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    const cmds = [
      MachineCommand(
        id: 'c1',
        machineId: 'm1',
        app: 'monitor',
        type: 'self_update',
        status: 'running',
        stage: UpgradeStage.downloading,
        stageMessage: '正在下载安装包（4.5 / 10.0 MB）',
        progress: 45,
        targetVersion: 'v0.8.0',
      ),
      MachineCommand(
        id: 'c2',
        machineId: 'm2',
        app: 'monitor',
        type: 'self_update',
        status: 'rolled_back',
        stage: UpgradeStage.rolledBack,
        stageMessage: '新版本启动崩溃，已自动切回旧版',
        targetVersion: 'v0.8.0',
      ),
    ];

    await tester.pumpWidget(
      MaterialApp(
        theme: QingyaTheme.light(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: const TextScaler.linear(1.25),
          ),
          child: child!,
        ),
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                UpgradeDeviceProgressCard(
                  command: cmds[1],
                  machineName: 'Production-Workstation-Alpha',
                  onDismiss: () {},
                ),
                const SizedBox(height: 12),
                UpgradeFleetBanner(
                  commands: cmds,
                  machineNames: const {
                    'm1': 'ThinkPad-X1-Carbon',
                    'm2': 'Production-Workstation-Alpha',
                  },
                  onDismissOne: (_) {},
                  onDismissFinished: () {},
                ),
              ],
            ),
          ),
        ),
      ),
    );
    // UpgradeFleetBanner 内含进行中任务的持续旋转指示器，使用 pump 验证首帧布局。
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('下载中 45%'), findsOneWidget);
    expect(find.text('已回滚旧版'), findsWidgets);
  });

  testWidgets(
    'Mobile SettingsPage shows 4 hub entries, drills into secondary sub-pages, and hides desktop island preview',
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues(const {'demo_mode': true});
      final prefs = await SharedPreferences.getInstance();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
          child: MaterialApp(
            theme: QingyaTheme.light(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(1.25),
              ),
              child: child!,
            ),
            home: const SettingsPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 主页呈现 5 组入口（含统一纳入的「MCP 网关」设置，不再平铺冗长控件）
      expect(find.text('连接与服务'), findsOneWidget);
      expect(find.text('MCP 网关'), findsOneWidget);
      expect(find.text('通知提醒'), findsOneWidget);
      expect(find.text('外观与显示'), findsOneWidget);
      expect(find.text('关于与更新'), findsOneWidget);
      expect(find.text('主题模式'), findsNothing);
      expect(find.text('接收通知'), findsNothing);

      // 进入「MCP 网关」二级子页并验证统一设置项与返回
      await tester.tap(find.text('MCP 网关'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('设备网关'), findsOneWidget);
      expect(find.text('全局默认策略'), findsOneWidget);
      await tester.tap(find.byTooltip('返回'));
      await tester.pumpAndSettle();
      expect(find.text('外观与显示'), findsOneWidget);

      // 进入「外观与显示」二级子页并验证返回
      await tester.tap(find.text('外观与显示'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('主题模式'), findsOneWidget);
      expect(find.text('色板风格'), findsOneWidget);

      await tester.tap(find.byTooltip('返回'));
      await tester.pumpAndSettle();
      expect(find.text('关于与更新'), findsOneWidget);

      // 进入「关于与更新」二级子页：手机端隐藏桌面专属的「灵动岛预览」
      await tester.tap(find.text('关于与更新'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('版本'), findsOneWidget);
      expect(find.text('检查更新'), findsOneWidget);
      expect(find.text('灵动岛预览'), findsNothing);
    },
  );

  testWidgets(
    'RequestRecordsPage renders compact performance strip cleanly on 360px phone',
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues(const {'demo_mode': true});
      final prefs = await SharedPreferences.getInstance();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
          child: MaterialApp(
            theme: QingyaTheme.light(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(1.25),
              ),
              child: child!,
            ),
            home: const RequestRecordsPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final stripFinder = find.byType(CompactPerfStrip);
      expect(stripFinder, findsOneWidget);
      expect(tester.getSize(stripFinder).height, lessThanOrEqualTo(96.0));
    },
  );

  testWidgets(
    'Mobile HomePage top-aligns single channel in 今日渠道 card without centered empty gap',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues(const {'demo_mode': true});
      final prefs = await SharedPreferences.getInstance();

      final singleChannelToday = TodayOverviewUsage(
        summary: const UsageSummary(
          from: null,
          to: null,
          metrics: UsageMetrics(realUsage: 330000000, eventCount: 42),
        ),
        hourlyTrend: const UsageBreakdown(
          from: null,
          to: null,
          groupBy: 'hour',
          groups: [],
        ),
        hourlyByAgent: const UsageBreakdown(
          from: null,
          to: null,
          groupBy: 'hour_agent',
          groups: [],
        ),
        byAgent: const UsageBreakdown(
          from: null,
          to: null,
          groupBy: 'agent',
          groups: [
            UsageBreakdownGroup(
              key: 'antigravity',
              metrics: UsageMetrics(realUsage: 330000000, eventCount: 42),
            ),
          ],
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPrefsProvider.overrideWithValue(prefs),
            todayOverviewUsageProvider.overrideWith(
              (ref) => _FixedTodayOverviewRepo(ref, singleChannelToday),
            ),
          ],
          child: MaterialApp(
            theme: QingyaTheme.dark(),
            home: const HomePage(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final titleFinder = find.text('今日渠道');
      final channelFinder = find.text('Antigravity');
      expect(titleFinder, findsOneWidget);
      expect(channelFinder, findsOneWidget);

      final titleBottom = tester.getBottomLeft(titleFinder).dy;
      final channelTop = tester.getTopLeft(channelFinder).dy;
      // 单条渠道应紧贴卡片标题下方顶部对齐，不再悬空居中在 196px 容器中间
      expect(channelTop - titleBottom, lessThanOrEqualTo(36.0));

      final cardFinder = find.ancestor(
        of: titleFinder,
        matching: find.byType(DashboardCard),
      );
      expect(tester.getSize(cardFinder.first).height, lessThanOrEqualTo(130.0));

      // 切换到「趋势」页签应平滑撑开展示图表且无溢出
      await tester.tap(find.text('趋势'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('今日趋势'), findsOneWidget);
    },
  );
}

class _FixedTodayOverviewRepo extends TodayOverviewRepository {
  _FixedTodayOverviewRepo(super.ref, TodayOverviewUsage fixed) : _fixed = fixed {
    state = AsyncValue.data(_fixed);
  }

  final TodayOverviewUsage _fixed;

  @override
  Future<void> refresh({bool silent = false}) async {
    state = AsyncValue.data(_fixed);
  }
}
