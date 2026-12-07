import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:qingya/data/repo/usage_insight_repository.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/widgets/usage_insight/usage_insight_drawer.dart';

Widget _wrapDrawer({
  required UsageInsightRequest request,
  required String title,
  UsageInsightActions actions = const UsageInsightActions(),
}) {
  return ProviderScope(
    overrides: [
      usageInsightProvider.overrideWith(
        (ref, req) async => buildDemoUsageInsight(req),
      ),
    ],
    child: MaterialApp(
      theme: QingyaTheme.light(),
      home: Scaffold(
        body: SizedBox(
          width: 720,
          height: 900,
          child: UsageInsightDrawerContent(
            initialRequest: request,
            initialTitle: title,
            actions: actions,
            inDesktopDrawer: true,
          ),
        ),
      ),
    ),
  );
}

void main() {
  test('ModelPriceInfo.estimateCostUsd handles long-context tiers and 1h cache', () {
    const model = ModelPriceInfo(
      modelId: 'claude-sonnet-4-6',
      inputPerM: 3,
      outputPerM: 15,
      cacheReadPerM: 0.30,
      cacheWritePerM: 3.75,
      cacheWrite1hPerM: 6.0,
      longContextThreshold: 200000,
      inputAbovePerM: 6,
      outputAbovePerM: 22.5,
      cacheReadAbovePerM: 0.60,
      cacheWriteAbovePerM: 7.50,
    );

    final tier0Cost = model.estimateCostUsd(
      const UsageMetrics(),
      tiers: const [
        UsagePromptTierStat(
          tier: 0,
          label: '常规上下文',
          inputTokens: 1000000,
          outputTokens: 1000000,
          cacheHitTokens: 1000000,
          cacheWriteTokens: 1000000,
          cacheWrite1hTokens: 500000,
        ),
      ],
    );
    // 3 + 15 + 0.30 + 0.5*3.75 + 0.5*6.0 = 23.175
    expect(tier0Cost, closeTo(23.175, 1e-6));

    final tier2Cost = model.estimateCostUsd(
      const UsageMetrics(),
      tiers: const [
        UsagePromptTierStat(
          tier: 2,
          label: '>200k 阶梯',
          inputTokens: 1000000,
          outputTokens: 1000000,
          cacheHitTokens: 1000000,
        ),
      ],
    );
    // 6 + 22.5 + 0.60 = 29.10
    expect(tier2Cost, closeTo(29.10, 1e-6));
  });

  testWidgets('model insight drawer renders profile, pricing, tiers and what-if calculator',
      (tester) async {
    var openSessionsCalled = false;
    var openRecordsCalled = false;

    await tester.pumpWidget(
      _wrapDrawer(
        request: const UsageInsightRequest(kind: 'model', key: 'claude-sonnet-4-6'),
        title: 'claude-sonnet-4-6',
        actions: UsageInsightActions(
          onOpenSessions: (_, __) => openSessionsCalled = true,
          onOpenRecords: (_, __) => openRecordsCalled = true,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('模型档案'), findsOneWidget);
    expect(find.text('模型档案与定价'), findsOneWidget);
    expect(find.textContaining('2026-02-17'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('替代模型账单试算'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('替代模型账单试算'), findsOneWidget);

    // 切换替代模型胶囊，验证实时重算文案更新。
    final haikuChip = find.text('Claude Haiku 4.5');
    await tester.ensureVisible(haikuChip);
    await tester.pumpAndSettle();
    await tester.tap(haikuChip);
    await tester.pumpAndSettle();
    expect(find.textContaining('如果换成 Claude Haiku 4.5'), findsOneWidget);

    await tester.tap(find.text('调用明细'));
    await tester.pumpAndSettle();
    expect(openRecordsCalled, isTrue);

    // 重新挂载抽屉验证「查看关联会话」按钮回调。
    await tester.pumpWidget(
      _wrapDrawer(
        request: const UsageInsightRequest(kind: 'model', key: 'claude-sonnet-4-6'),
        title: 'claude-sonnet-4-6',
        actions: UsageInsightActions(
          onOpenSessions: (_, __) => openSessionsCalled = true,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看关联会话'));
    await tester.pumpAndSettle();
    expect(openSessionsCalled, isTrue);
  });

  testWidgets('day insight drawer supports stepping to previous day', (tester) async {
    await tester.pumpWidget(
      _wrapDrawer(
        request: const UsageInsightRequest(kind: 'day', key: '2026-12-06'),
        title: '2026-12-06',
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('单日日报'), findsOneWidget);
    expect(find.text('2026-12-06'), findsOneWidget);
    expect(find.text('当日 24 小时消耗时间轴'), findsOneWidget);

    await tester.tap(find.byTooltip('前一天'));
    await tester.pumpAndSettle();
    expect(find.text('2026-12-05'), findsOneWidget);
  });

  testWidgets('mover, agent, project, machine and rhythm drawers all render cleanly',
      (tester) async {
    final cases = <(UsageInsightRequest, String, String)>[
      (
        const UsageInsightRequest(
          kind: 'mover',
          moverDim: 'model',
          key: 'claude-sonnet-4-6',
        ),
        'claude-sonnet-4-6',
        '涨跌三因子归因',
      ),
      (
        const UsageInsightRequest(kind: 'agent', key: 'claude'),
        'Claude Code',
        '工具效率体检',
      ),
      (
        const UsageInsightRequest(
          kind: 'project',
          key: 'ThinkPad-X1\x1f/work/agent-status',
        ),
        'agent-status',
        '项目概况',
      ),
      (
        const UsageInsightRequest(kind: 'machine', key: 'ThinkPad-X1'),
        'ThinkPad-X1',
        '工作站状态',
      ),
      (
        const UsageInsightRequest(kind: 'rhythm', weekday: 2, hour: 14),
        '周三 14:00',
        '响应体感',
      ),
      (
        const UsageInsightRequest(kind: 'rhythm', hour: 14),
        '每日 14:00 汇总',
        '该时刻周一至周日分布',
      ),
    ];

    for (final (req, title, expectedHeading) in cases) {
      await tester.pumpWidget(_wrapDrawer(request: req, title: title));
      await tester.pumpAndSettle();
      expect(
        find.text(expectedHeading),
        findsOneWidget,
        reason: 'expected "$expectedHeading" for kind=${req.kind}',
      );
    }
  });

  testWidgets(
      'mobile 360px insight drawers render all 7 kinds without overflow or double-v version',
      (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final cases = <(UsageInsightRequest, String, UsageInsightData?)>[
      (
        const UsageInsightRequest(kind: 'model', key: 'claude-sonnet-4-6'),
        'claude-sonnet-4-6',
        null,
      ),
      (
        const UsageInsightRequest(kind: 'agent', key: 'claude'),
        'Claude Code',
        null,
      ),
      (
        const UsageInsightRequest(
          kind: 'project',
          key: 'ThinkPad-X1-Carbon-Workstation\x1f/work/agent-status',
        ),
        'agent-status',
        null,
      ),
      (
        const UsageInsightRequest(kind: 'machine', key: 'ThinkPad-X1'),
        'ThinkPad-X1',
        UsageInsightData(
          kind: 'machine',
          key: 'ThinkPad-X1',
          title: 'ThinkPad-X1',
          subtitle: '在线 · windows',
          summary: const UsageMetrics(
            realUsage: 18400000,
            estimatedCostUsd: 12.45,
            cacheHitTokens: 14200000,
            cacheHitRate: 0.84,
            eventCount: 156,
            priced: true,
          ),
          extra: const UsageInsightExtra(
            machineId: 'm1',
            machineName: 'ThinkPad-X1',
            platform: 'windows',
            arch: 'amd64',
            version: 'v0.7.4',
            online: true,
            sessionCount: 24,
            activeDays: 7,
          ),
        ),
      ),
      (
        const UsageInsightRequest(kind: 'day', key: '2026-12-06'),
        '2026-12-06',
        null,
      ),
      (
        const UsageInsightRequest(kind: 'rhythm', weekday: 2, hour: 14),
        '周三 14:00',
        null,
      ),
      (
        const UsageInsightRequest(
          kind: 'mover',
          moverDim: 'model',
          key: 'claude-sonnet-4-6',
        ),
        'claude-sonnet-4-6',
        null,
      ),
    ];

    for (final (req, title, customData) in cases) {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            usageInsightProvider.overrideWith(
              (ref, r) async => customData ?? buildDemoUsageInsight(r),
            ),
          ],
          child: MaterialApp(
            theme: QingyaTheme.light(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(1.25),
              ),
              child: child!,
            ),
            home: Scaffold(
              body: UsageInsightDrawerContent(
                initialRequest: req,
                initialTitle: title,
                inDesktopDrawer: false,
                actions: UsageInsightActions(
                  onTogglePageFilter: (_, __) {},
                  onOpenRecords: (_, __) {},
                  onOpenSessions: (_, __) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'initial overflow on ${req.kind}');

      // 向下滚动确保模型试算、上下文阶梯、占比列表与重度会话卡片全部被构建且无溢出。
      final scrollable = find.byType(Scrollable).first;
      await tester.drag(scrollable, const Offset(0, -500));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'scroll overflow on ${req.kind}');

      if (req.kind == 'machine') {
        expect(find.text('v0.7.4'), findsOneWidget);
        expect(find.text('vv0.7.4'), findsNothing);
      }
    }
  });

  testWidgets(
      'mobile bottom sheet closes synchronously before pushing records or sessions route',
      (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final router = GoRouter(
      initialLocation: '/usage',
      routes: [
        GoRoute(
          path: '/usage',
          builder: (context, _) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () {
                  showUsageInsightDrawer(
                    context,
                    request: const UsageInsightRequest(
                      kind: 'model',
                      key: 'claude-sonnet-4-6',
                    ),
                    initialTitle: 'claude-sonnet-4-6',
                    actions: UsageInsightActions(
                      onOpenRecords: (_, __) => context.push('/mobile-records'),
                      onOpenSessions: (_, __) => context.push('/history'),
                    ),
                  );
                },
                child: const Text('打开洞察'),
              ),
            ),
          ),
        ),
        GoRoute(
          path: '/mobile-records',
          builder: (_, __) => const Scaffold(body: Text('调用明细目标页')),
        ),
        GoRoute(
          path: '/history',
          builder: (_, __) => const Scaffold(body: Text('历史会话目标页')),
        ),
      ],
    );
    addTearDown(router.dispose);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          usageInsightProvider.overrideWith(
            (ref, req) async => buildDemoUsageInsight(req),
          ),
        ],
        child: MaterialApp.router(
          theme: QingyaTheme.light(),
          routerConfig: router,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 1. 打开底部抽屉 → 点击「调用明细」→ 抽屉关闭且目标页保持留在栈顶。
    await tester.tap(find.text('打开洞察'));
    await tester.pumpAndSettle();
    expect(find.text('调用明细'), findsOneWidget);

    await tester.tap(find.text('调用明细'));
    await tester.pumpAndSettle();
    expect(find.text('调用明细目标页'), findsOneWidget);
    expect(find.text('模型档案'), findsNothing);

    // 2. 返回用量页，再次打开底部抽屉 → 点击「查看关联会话」→ 目标页同样稳稳保留。
    router.pop();
    await tester.pumpAndSettle();

    await tester.tap(find.text('打开洞察'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看关联会话'));
    await tester.pumpAndSettle();
    expect(find.text('历史会话目标页'), findsOneWidget);
    expect(find.text('模型档案'), findsNothing);
  });
}
