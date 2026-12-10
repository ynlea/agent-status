import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/app.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/pages/devices_page.dart';
import 'package:qingya/ui/pages/home_page.dart';
import 'package:qingya/ui/pages/settings_page.dart';
import 'package:qingya/ui/pages/usage_page.dart';
import 'package:qingya/ui/shell/responsive_layout.dart';
import 'package:qingya/ui/widgets/charts/multi_dim_ranking_grid.dart';
import 'package:qingya/ui/widgets/charts/usage_trend_chart.dart';
import 'package:qingya/ui/widgets/common/interactive_stat_tiles.dart';
import 'package:qingya/ui/widgets/mcp/mcp_live_routing_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  Future<void> pumpDemoApp(
    WidgetTester tester, {
    required Size size,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    SharedPreferences.setMockInitialValues(const {'demo_mode': true});
    final prefs = await SharedPreferences.getInstance();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
        child: MediaQuery(
          data: MediaQueryData(
            size: size,
            disableAnimations: true,
          ),
          child: const QingyaApp(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('viewport breakpoints & fluid helpers scale cleanly up to 2560px',
      (tester) async {
    Future<void> checkWidth(
      double w, {
      required QingyaViewport expected,
      required bool expectedExpanded,
      required bool expectedUltraWide,
      required double expectedPad,
    }) async {
      QingyaViewport? gotViewport;
      bool? gotExpanded;
      bool? gotUltra;
      double? gotPad;

      await tester.pumpWidget(
        MediaQuery(
          data: MediaQueryData(size: Size(w, 1440)),
          child: Builder(
            builder: (context) {
              gotViewport = viewportOf(context);
              gotExpanded = gotViewport!.isExpanded;
              gotUltra = gotViewport!.isUltraWide;
              gotPad = qingyaHorizontalPadding(context);
              return const SizedBox.shrink();
            },
          ),
        ),
      );

      expect(gotViewport, expected);
      expect(gotExpanded, expectedExpanded);
      expect(gotUltra, expectedUltraWide);
      expect(gotPad, expectedPad);
    }

    await checkWidth(
      390,
      expected: QingyaViewport.compact,
      expectedExpanded: false,
      expectedUltraWide: false,
      expectedPad: 16,
    );
    await checkWidth(
      900,
      expected: QingyaViewport.medium,
      expectedExpanded: false,
      expectedUltraWide: false,
      expectedPad: 24,
    );
    await checkWidth(
      1280,
      expected: QingyaViewport.expanded,
      expectedExpanded: true,
      expectedUltraWide: false,
      expectedPad: 24,
    );
    await checkWidth(
      1920,
      expected: QingyaViewport.ultraWide,
      expectedExpanded: true,
      expectedUltraWide: true,
      expectedPad: 30,
    );
    await checkWidth(
      2560,
      expected: QingyaViewport.ultraWide,
      expectedExpanded: true,
      expectedUltraWide: true,
      expectedPad: 36,
    );

    expect(qingyaGridColumns(2168, minCardWidth: 330, maxColumns: 5), 5);
    expect(qingyaGridColumns(1640, minCardWidth: 330, maxColumns: 5), 4);
    expect(qingyaGridColumns(1172, minCardWidth: 330, maxColumns: 5), 3);
    expect(qingyaGridColumns(760, minCardWidth: 330, maxColumns: 5), 2);
  });

  testWidgets(
    '2560x1440 HomePage fills ultra-wide canvas (>2000px) and scales chart height',
    (tester) async {
      await pumpDemoApp(tester, size: const Size(2560, 1440));
      expect(tester.takeException(), isNull);
      expect(find.byType(HomePage), findsOneWidget);

      final statFinder = find.descendant(
        of: find.byType(HomePage),
        matching: find.byType(InteractiveStatTiles<String>),
      );
      expect(statFinder, findsOneWidget);
      final statSize = tester.getSize(statFinder);
      expect(statSize.width, greaterThan(2000));

      final trendFinder = find.descendant(
        of: find.byType(HomePage),
        matching: find.byType(UsageTrendChartCard),
      );
      expect(trendFinder, findsOneWidget);
      final trendSize = tester.getSize(trendFinder);
      expect(trendSize.height, greaterThanOrEqualTo(460));
    },
  );

  testWidgets(
    'MultiDimRankingGrid renders 4 columns in a single row on 2560px and 2x2 on 1280px',
    (tester) async {
      const sampleGroup = UsageBreakdownGroup(
        key: 'claude-sonnet-4-5',
        metrics: UsageMetrics(
          realUsage: 1200000,
          estimatedCostUsd: 0.42,
          eventCount: 12,
          priced: true,
        ),
      );

      Widget buildGrid(double width) => MaterialApp(
            theme: QingyaTheme.light(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: SizedBox(
                  width: width,
                  child: const MultiDimRankingGrid(
                    metric: UsageTrendMetric.tokens,
                    modelGroups: [sampleGroup],
                    agentGroups: [sampleGroup],
                    projectGroups: [sampleGroup],
                    machineGroups: [sampleGroup],
                  ),
                ),
              ),
            ),
          );

      // 超宽屏：4 张排行卡一字排开在同一行
      tester.view.physicalSize = const Size(2560, 1440);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(buildGrid(2160));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final cardsWide = find.byType(RankingSlotCard);
      expect(cardsWide, findsNWidgets(4));
      final ysWide = [
        for (var i = 0; i < 4; i++) tester.getTopLeft(cardsWide.at(i)).dy,
      ];
      expect(ysWide.every((y) => (y - ysWide.first).abs() < 1.0), isTrue);

      // 标准桌面 1160px 内容区：保持 2x2 矩阵
      await tester.pumpWidget(buildGrid(1160));
      await tester.pumpAndSettle();
      final cardsStd = find.byType(RankingSlotCard);
      expect(cardsStd, findsNWidgets(4));
      final y0 = tester.getTopLeft(cardsStd.at(0)).dy;
      final y1 = tester.getTopLeft(cardsStd.at(1)).dy;
      final y2 = tester.getTopLeft(cardsStd.at(2)).dy;
      expect((y0 - y1).abs(), lessThan(1.0));
      expect(y2, greaterThan(y0 + 100));
    },
  );

  testWidgets(
    '2560x1440 UsagePage fills ultra-wide width cleanly without overflow',
    (tester) async {
      await pumpDemoApp(tester, size: const Size(2560, 1440));

      await tester.tap(find.text('用量').first);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(UsagePage), findsOneWidget);

      final statFinder = find.descendant(
        of: find.byType(UsagePage),
        matching: find.byType(InteractiveStatTiles<UsageTrendMetric>),
      );
      expect(statFinder, findsOneWidget);
      expect(tester.getSize(statFinder).width, greaterThan(2000));
    },
  );

  testWidgets(
    '2560x1440 SettingsPage displays persistent two-pane split workspace',
    (tester) async {
      tester.view.physicalSize = const Size(2560, 1440);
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
      expect(tester.takeException(), isNull);

      // 左侧无边框极简导航栏与右侧默认分组「连接与服务」同时可见，无需二级跳转返回
      expect(find.text('通知提醒'), findsOneWidget);
      expect(find.text('外观与显示'), findsOneWidget);
      expect(find.text('中心服务'), findsOneWidget);
      expect(find.byTooltip('返回'), findsNothing);
      expect(find.byType(VerticalDivider), findsWidgets);

      // 点击左侧「外观与显示」，右侧平滑切换且左侧导航栏保持常驻
      await tester.tap(find.text('外观与显示'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('界面外观'), findsOneWidget);
      expect(find.text('关于与更新'), findsOneWidget);
    },
  );

  testWidgets(
    '2560x1440 Live Routing expands edge-to-edge full viewport without extra deck or width cap',
    (tester) async {
      await pumpDemoApp(tester, size: const Size(2560, 1440));

      await tester.tap(find.text('实时路由').first);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final cardFinder = find.byType(McpLiveRoutingCard);
      expect(cardFinder, findsOneWidget);
      final cardSize = tester.getSize(cardFinder);
      // 突破原有 2240 宽度上限并撑满 1440p 纵深
      expect(cardSize.width, greaterThan(2240));
      expect(cardSize.height, greaterThan(1000));

      // 不额外堆叠底层面板
      expect(find.text('实时调用流'), findsNothing);
      expect(find.text('上游负载与连接'), findsNothing);

      // 点击回放最近调用，验证光学脉冲动效与无异常
      final replayBtn = find.text('回放最近调用');
      expect(replayBtn, findsOneWidget);
      await tester.tap(replayBtn);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    '2560x1440 singleMachineMode DeviceDetailPage uses two-column workstation split',
    (tester) async {
      tester.view.physicalSize = const Size(2560, 1440);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues(const {'demo_mode': true});
      final prefs = await SharedPreferences.getInstance();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
          child: MaterialApp(
            theme: QingyaTheme.light(),
            home: const DeviceDetailPage(
              machineId: 'm-thinkbook',
              singleMachineMode: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final mgmtRect = tester.getRect(find.text('本机管理'));
      final usageRect = tester.getRect(find.text('近 7 天用量'));
      // 左右双栏并排：近 7 天用量卡片位于本机管理卡片右侧
      expect(usageRect.left, greaterThan(mgmtRect.right + 100));
    },
  );

  testWidgets('2560x1440 showQingyaDetailDrawer scales drawer width generously',
      (tester) async {
    tester.view.physicalSize = const Size(2560, 1440);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final contentKey = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        theme: QingyaTheme.light(),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () {
                showQingyaDetailDrawer<void>(
                  context,
                  title: '测试详情',
                  child: SizedBox.expand(key: contentKey),
                );
              },
              child: const Text('打开抽屉'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开抽屉'));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byKey(contentKey)).width, greaterThan(1000));
  });

  testWidgets(
    '2560x1440 full sidebar tour renders every primary and workspace page cleanly without overflow',
    (tester) async {
      await pumpDemoApp(tester, size: const Size(2560, 1440));
      expect(tester.takeException(), isNull);

      for (final label in const [
        '会话',
        '设备',
        '用量',
        '订阅额度',
        '调用记录',
        'Agent代理',
        'MCP管理',
        'SKILL管理',
        'SKILL市场',
        '项目覆写',
        '实时路由',
        '调用日志',
        '设置',
      ]) {
        final navTarget = find.text(label);
        if (navTarget.evaluate().isEmpty) continue;
        await tester.tap(navTarget.first);
        await tester.pumpAndSettle();
        expect(
          tester.takeException(),
          isNull,
          reason: 'Page "$label" threw layout/render exception at 2560x1440',
        );
      }
    },
  );
}
