import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/api/rest_client.dart';
import 'package:qingya/data/prefs/active_connection.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/quota_repository.dart';
import 'package:qingya/data/repo/session_history_repository.dart';
import 'package:qingya/data/repo/status_repository.dart';
import 'package:qingya/data/repo/usage_repository.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/pages/session_detail_page.dart';
import 'package:qingya/ui/pages/sessions_page.dart';
import 'package:qingya/ui/widgets/session_card.dart';
import 'package:qingya/ui/widgets/session_live_flow_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FixedStatusRepo extends StatusRepository {
  _FixedStatusRepo(super.ref, this._snap);
  final StatusSnapshot _snap;

  @override
  Future<void> refresh() async {
    state = _snap;
  }
}

class _FixedHistoryRepo extends SessionHistoryRepository {
  _FixedHistoryRepo(super.ref, this._items);
  final List<SessionHistoryItem> _items;

  @override
  Future<void> ensureLoaded() async {
    state = SessionHistoryState(
      items: _items,
      total: _items.length,
      initialized: true,
    );
  }

  @override
  Future<void> refresh({bool silent = false}) => ensureLoaded();

  @override
  Future<void> refreshLiveMetrics({bool force = false}) async {}
}

class _FakeLiveRestClient extends RestClient {
  _FakeLiveRestClient(this.pages)
      : super(baseUrl: 'https://example.test', apiKey: 'k-test');

  final List<SessionHistoryPage> pages;
  int fetchCount = 0;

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
    final idx = fetchCount < pages.length ? fetchCount : pages.length - 1;
    fetchCount++;
    return pages[idx];
  }
}

class _SignalTrackingHistoryRepo extends SessionHistoryRepository {
  _SignalTrackingHistoryRepo(super.ref, this._initial, this._updated);

  final List<SessionHistoryItem> _initial;
  final List<SessionHistoryItem> _updated;
  int scheduleCount = 0;
  int liveRefreshCount = 0;

  @override
  Future<void> ensureLoaded() async {
    state = SessionHistoryState(
      items: _initial,
      liveItems: _initial,
      total: _initial.length,
      initialized: true,
    );
  }

  @override
  void scheduleLiveMetricsRefresh() {
    scheduleCount++;
    state = state.copyWith(
      liveItems: _updated,
      items: _updated,
      liveUpdatedAt: DateTime.now(),
    );
  }

  @override
  Future<void> refreshLiveMetrics({bool force = false}) async {
    liveRefreshCount++;
  }
}

class _NoopTodayRepo extends TodayOverviewRepository {
  _NoopTodayRepo(super.ref) {
    state = const AsyncData(null);
  }

  @override
  Future<void> refresh({bool silent = false}) async {}
}

class _FixedQuotaRepo extends QuotaRepository {
  _FixedQuotaRepo(super.ref, this._quotas);
  final List<AgentQuotaSnapshot> _quotas;

  @override
  Future<void> refresh({bool silent = false}) async {
    state = QuotaState(quotas: _quotas, initialized: true);
  }
}

void main() {
  final now = DateTime(2026, 12, 11, 14, 0);

  List<Machine> sampleMachines() => [
        Machine(
          machineId: 'm-win',
          machineName: 'Win-Desktop',
          platform: 'windows',
          online: true,
          lastSeenAt: now,
        ),
        Machine(
          machineId: 'm-mac',
          machineName: 'MacBook-Pro',
          platform: 'darwin',
          online: true,
          lastSeenAt: now,
        ),
      ];

  List<Session> sampleSessions() => [
        Session(
          machineId: 'm-win',
          machineName: 'Win-Desktop',
          agent: 'claude',
          sessionId: 's-confirm',
          displayName: '迁移数据库索引前等待命令审批',
          message: '',
          attentionReason: '等待命令审批',
          cwd: '/work/agent-status',
          state: SessionState.confirm,
          startedAt: now.subtract(const Duration(minutes: 4)),
          updatedAt: now,
          realUsage: 142000,
        ),
        Session(
          machineId: 'm-win',
          machineName: 'Win-Desktop',
          agent: 'codex',
          sessionId: 's-work-1',
          displayName: '重构会话页流向拓扑组件',
          message: '',
          cwd: '/work/agent-status',
          state: SessionState.working,
          startedAt: now.subtract(const Duration(minutes: 15)),
          updatedAt: now,
          realUsage: 286000,
        ),
        Session(
          machineId: 'm-mac',
          machineName: 'MacBook-Pro',
          agent: 'antigravity',
          sessionId: 's-work-2',
          displayName: '优化多设备实时同步防抖',
          message: '',
          cwd: '/work/qingya-cloud',
          state: SessionState.working,
          startedAt: now.subtract(const Duration(minutes: 9)),
          updatedAt: now,
          realUsage: 194000,
        ),
      ];

  List<SessionHistoryItem> sampleHistory() => [
        SessionHistoryItem(
          machineId: 'm-win',
          machineName: 'Win-Desktop',
          agent: 'claude',
          sessionId: 's-confirm',
          title: '迁移数据库索引前等待命令审批',
          cwd: '/work/agent-status',
          models: const ['claude-opus-4-6'],
          metrics: const UsageMetrics(
            realUsage: 142000,
            cacheHitRate: 0.86,
            avgTtftMs: 1200,
          ),
        ),
        SessionHistoryItem(
          machineId: 'm-win',
          machineName: 'Win-Desktop',
          agent: 'codex',
          sessionId: 's-work-1',
          title: '重构会话页流向拓扑组件',
          cwd: '/work/agent-status',
          models: const ['gpt-5.4'],
          subagentCount: 2,
          metrics: const UsageMetrics(
            realUsage: 286000,
            cacheHitRate: 0.90,
            avgTps: 78.2,
            avgTtftMs: 900,
          ),
        ),
        SessionHistoryItem(
          machineId: 'm-mac',
          machineName: 'MacBook-Pro',
          agent: 'antigravity',
          sessionId: 's-work-2',
          title: '优化多设备实时同步防抖',
          cwd: '/work/qingya-cloud',
          models: const ['gemini-3.1-pro'],
          metrics: const UsageMetrics(
            realUsage: 194000,
            cacheHitRate: 0.80,
            avgTps: 64.0,
            avgTtftMs: 1100,
          ),
        ),
      ];

  List<AgentQuotaSnapshot> sampleQuotas() => const [
        AgentQuotaSnapshot(
          machineId: 'm-win',
          agent: 'claude',
          machineOnline: true,
          buckets: [
            QuotaBucket(
              id: 'opus-weekly',
              label: 'Opus',
              window: '7d',
              remainingPct: 62,
            ),
          ],
        ),
        AgentQuotaSnapshot(
          machineId: 'm-win',
          agent: 'codex',
          machineOnline: true,
          buckets: [
            QuotaBucket(
              id: 'primary',
              label: '5h',
              window: '5h',
              remainingPct: 78,
            ),
          ],
        ),
      ];

  group('buildSessionFlowViewModel', () {
    test('按模型聚合会关联历史模型、订阅额度余量与实时平均流速', () {
      final vm = buildSessionFlowViewModel(
        sessions: sampleSessions(),
        machines: sampleMachines(),
        childCountByParent: const {'m-win|codex|s-work-1': 2},
        historyItems: sampleHistory(),
        targetMode: SessionFlowTargetMode.model,
        quotas: sampleQuotas(),
      );

      expect(vm.leftNodes.length, 3);
      expect(vm.rightTargets.length, 3);
      expect(vm.hub.isDormant, isFalse);
      expect(vm.hub.workingCount, 2);
      expect(vm.hub.confirmCount, 1);
      expect(vm.hub.heroUnit, 'tok/s');
      expect(vm.hub.heroLabel, '实时平均流速');
      expect(vm.hub.heroValue, '71.1'); // (78.2 + 64.0) / 2 = 71.1
      expect(vm.hub.avgCacheHitRate, isNotNull);
      expect(vm.hub.avgTtftMs, isNotNull);

      final opus =
          vm.rightTargets.firstWhere((t) => t.title == 'claude-opus-4-6');
      expect(opus.quotaRemainingPct, 62);
      expect(opus.hasConfirmOnly, isTrue);

      final gpt = vm.rightTargets.firstWhere((t) => t.title == 'gpt-5.4');
      expect(gpt.quotaRemainingPct, 78);
      expect(gpt.hasWorking, isTrue);
      expect(gpt.avgTps, closeTo(78.2, 0.01));

      // 同去向聚合多条工作中会话时，右侧节点速度同样按均值计算而非叠加
      final sameModelHistory = [
        sampleHistory()[0],
        sampleHistory()[1],
        SessionHistoryItem(
          machineId: 'm-mac',
          machineName: 'MacBook-Pro',
          agent: 'antigravity',
          sessionId: 's-work-2',
          title: '优化多设备实时同步防抖',
          cwd: '/work/qingya-cloud',
          models: const ['gpt-5.4'],
          metrics: const UsageMetrics(
            realUsage: 194000,
            cacheHitRate: 0.80,
            avgTps: 64.0,
            avgTtftMs: 1100,
          ),
        ),
      ];
      final sharedModelVm = buildSessionFlowViewModel(
        sessions: sampleSessions(),
        machines: sampleMachines(),
        childCountByParent: const {},
        historyItems: sameModelHistory,
        targetMode: SessionFlowTargetMode.model,
      );
      final sharedGpt =
          sharedModelVm.rightTargets.firstWhere((t) => t.title == 'gpt-5.4');
      expect(sharedGpt.avgTps, closeTo(71.1, 0.01));
    });

    test('缺失历史模型与流速时优雅回退代理渠道与累计消耗口径', () {
      final vm = buildSessionFlowViewModel(
        sessions: sampleSessions(),
        machines: sampleMachines(),
        childCountByParent: const {},
        historyItems: const [],
        targetMode: SessionFlowTargetMode.model,
      );

      expect(vm.rightTargets.every((t) => t.isAgentFallback), isTrue);
      expect(vm.hub.heroUnit, 'tokens');
      expect(vm.hub.heroLabel, '活跃累计消耗');
    });

    test('按项目与按设备维度正确聚合会话数与占比', () {
      final byProject = buildSessionFlowViewModel(
        sessions: sampleSessions(),
        machines: sampleMachines(),
        childCountByParent: const {},
        historyItems: sampleHistory(),
        targetMode: SessionFlowTargetMode.project,
      );
      expect(byProject.rightTargets.length, 2);
      expect(byProject.rightTargets.first.title, 'agent-status');
      expect(byProject.rightTargets.first.sessionCount, 2);

      final byMachine = buildSessionFlowViewModel(
        sessions: sampleSessions(),
        machines: sampleMachines(),
        childCountByParent: const {},
        historyItems: sampleHistory(),
        targetMode: SessionFlowTargetMode.machine,
      );
      expect(byMachine.rightTargets.length, 2);
      expect(byMachine.rightTargets.first.title, 'Win-Desktop');
      expect(byMachine.rightTargets.first.sessionCount, 2);
    });

    test('无活跃会话时进入静息态且不触发实时流动画', () {
      final vm = buildSessionFlowViewModel(
        sessions: const [],
        machines: sampleMachines(),
        childCountByParent: const {},
        historyItems: const [],
        targetMode: SessionFlowTargetMode.model,
        todayMetrics: const UsageMetrics(realUsage: 1020000),
      );
      expect(vm.hub.isDormant, isTrue);
      expect(vm.hasLiveCurves, isFalse);
      expect(vm.hub.heroValue, '0');
      expect(vm.hub.heroRightNote, contains('今日'));
    });
  });

  testWidgets(
    '桌面宽屏默认展示轻芽会话流向中枢，支持切换右侧维度、锁定目标、切回列表及打开详情',
    (tester) async {
      tester.view.physicalSize = const Size(1360, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues(const {'demo_mode': true});
      final prefs = await SharedPreferences.getInstance();

      final snap = StatusSnapshot(
        connected: true,
        machines: sampleMachines(),
        sessions: sampleSessions(),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPrefsProvider.overrideWithValue(prefs),
            statusRepositoryProvider.overrideWith(
              (ref) => _FixedStatusRepo(ref, snap),
            ),
            sessionHistoryRepositoryProvider.overrideWith(
              (ref) => _FixedHistoryRepo(ref, sampleHistory()),
            ),
            quotaRepositoryProvider.overrideWith(
              (ref) => _FixedQuotaRepo(ref, sampleQuotas()),
            ),
          ],
          child: MediaQuery(
            data: const MediaQueryData(
              size: Size(1360, 860),
              disableAnimations: true,
            ),
            child: MaterialApp(
              theme: QingyaTheme.dark(),
              home: const SessionsPage(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 默认呈现三栏流向中枢
      expect(find.byType(SessionLiveFlowPanel), findsOneWidget);
      expect(find.text('轻芽会话中枢'), findsOneWidget);
      expect(find.text('模型去向'), findsOneWidget);
      expect(find.text('gpt-5.4'), findsOneWidget);
      expect(find.text('余 62%'), findsOneWidget);

      // 切换右侧维度到「按项目」与「按设备」
      await tester.tap(find.text('按项目'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('项目去向'), findsOneWidget);

      await tester.tap(find.text('按设备'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('设备去向'), findsOneWidget);
      expect(find.text('Win-Desktop'), findsOneWidget);

      // 点击右侧目标锁定聚焦，再点击清除锁定
      await tester.tap(find.text('Win-Desktop'));
      await tester.pumpAndSettle();
      expect(find.text('已锁定：Win-Desktop'), findsOneWidget);
      await tester.tap(find.text('已锁定：Win-Desktop'));
      await tester.pumpAndSettle();
      expect(find.text('已锁定：Win-Desktop'), findsNothing);

      // 切换回经典列表模式展示 SessionCard
      await tester.tap(find.text('列表'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(SessionLiveFlowPanel), findsNothing);
      expect(find.byType(SessionCard), findsNWidgets(3));

      // 切回流向图并点击左侧会话打开详情抽屉
      await tester.tap(find.text('流向'));
      await tester.pumpAndSettle();
      expect(find.byType(SessionLiveFlowPanel), findsOneWidget);
      await tester.tap(find.text('重构会话页流向拓扑组件'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      expect(find.byType(SessionDetailPage), findsOneWidget);
    },
  );

  testWidgets(
    '无活跃会话时宽屏展示静息中枢与历史入口（深浅双主题零溢出）',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues(const {'demo_mode': true});
      final prefs = await SharedPreferences.getInstance();

      final emptySnap = StatusSnapshot(
        connected: true,
        machines: sampleMachines(),
        sessions: const [],
      );

      for (final theme in [QingyaTheme.dark(), QingyaTheme.light()]) {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              statusRepositoryProvider.overrideWith(
                (ref) => _FixedStatusRepo(ref, emptySnap),
              ),
              sessionHistoryRepositoryProvider.overrideWith(
                (ref) => _FixedHistoryRepo(ref, sampleHistory()),
              ),
            ],
            child: MediaQuery(
              data: const MediaQueryData(
                size: Size(1280, 800),
                disableAnimations: true,
              ),
              child: MaterialApp(
                theme: theme,
                home: const SessionsPage(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(SessionLiveFlowPanel), findsOneWidget);
        expect(find.text('轻芽会话中枢'), findsOneWidget);
        expect(find.text('查看历史会话'), findsOneWidget);
      }
    },
  );

  testWidgets(
    '多尺寸桌面视口下流向中枢自适应满屏居中，且仅已完成会话时展示已完成计数',
    (tester) async {
      SharedPreferences.setMockInitialValues(const {'demo_mode': true});
      final prefs = await SharedPreferences.getInstance();

      final doneOnlySnap = StatusSnapshot(
        connected: true,
        machines: sampleMachines(),
        sessions: [
          Session(
            machineId: 'm-win',
            machineName: 'Win-Desktop',
            agent: 'antigravity',
            sessionId: 's-done-only',
            displayName: '当前服务端是更新了的吧？',
            message: '',
            cwd: '/work/agent-status',
            state: SessionState.done,
            startedAt: now.subtract(const Duration(minutes: 20)),
            updatedAt: now,
            realUsage: 35100000,
          ),
        ],
      );

      for (final vp in const [
        Size(900, 760),
        Size(1280, 800),
        Size(1920, 1080),
        Size(2560, 1440),
      ]) {
        tester.view.physicalSize = vp;
        tester.view.devicePixelRatio = 1.0;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              statusRepositoryProvider.overrideWith(
                (ref) => _FixedStatusRepo(ref, doneOnlySnap),
              ),
              sessionHistoryRepositoryProvider.overrideWith(
                (ref) => _FixedHistoryRepo(ref, sampleHistory()),
              ),
            ],
            child: MediaQuery(
              data: MediaQueryData(size: vp, disableAnimations: true),
              child: MaterialApp(
                theme: QingyaTheme.dark(),
                home: const SessionsPage(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(SessionLiveFlowPanel), findsOneWidget);
        expect(find.text(' 已完成'), findsOneWidget);

        // 验证中枢卡片在大屏下位于视口纵横视觉中心，而非悬浮在顶部半屏
        final hubTitleCenter = tester.getCenter(find.text('轻芽会话中枢'));
        expect(
          hubTitleCenter.dx,
          inInclusiveRange(vp.width * 0.40, vp.width * 0.60),
        );
        expect(
          hubTitleCenter.dy,
          inInclusiveRange(vp.height * 0.34, vp.height * 0.62),
        );
      }
      tester.view.reset();
    },
  );

  group('SessionFlowAnimationClock', () {
    test('连续积分相位在非整数倍速率与动态 TPS 切换时绝无回绕跳变', () {
      final clock = SessionFlowAnimationClock();
      clock.syncLinkRates(
        const {'L:s1': 0.36 * 1.38, 'R:m1': 0.36 * 1.19},
        const {'L:s1': 0.14, 'R:m1': 0.28},
      );

      var prevL = clock.phaseFor('L:s1');
      var prevR = clock.phaseFor('R:m1');
      var prevDash = clock.dashOffset;

      // 模拟 60fps 持续推进 6 秒（跨越多轮周期），中途动态变更速率
      for (var frame = 0; frame < 360; frame++) {
        if (frame == 180) {
          clock.syncLinkRates(
            const {'L:s1': 0.36 * 1.52, 'R:m1': 0.36 * 0.94},
            const {'L:s1': 0.14, 'R:m1': 0.28},
          );
          // 速率变更瞬间相位应纹丝不动
          expect(clock.phaseFor('L:s1'), closeTo(prevL, 1e-9));
          expect(clock.phaseFor('R:m1'), closeTo(prevR, 1e-9));
        }
        clock.advance(const Duration(milliseconds: 16));
        final nextL = clock.phaseFor('L:s1');
        final nextR = clock.phaseFor('R:m1');
        final deltaL = (nextL - prevL + 1.0) % 1.0;
        final deltaR = (nextR - prevR + 1.0) % 1.0;
        expect(deltaL, greaterThan(0.0));
        expect(deltaL, lessThan(0.02));
        expect(deltaR, greaterThan(0.0));
        expect(deltaR, lessThan(0.02));
        expect(clock.breath, inInclusiveRange(0.0, 1.0));
        expect(clock.dashOffset, greaterThan(prevDash));
        prevL = nextL;
        prevR = nextR;
        prevDash = clock.dashOffset;
      }

      clock.dispose();
    });
  });

  test('SessionHistoryRepository.refreshLiveMetrics 静默刷新实时 TPS 与用量且保留历史筛选条件',
      () async {
    final fakeClient = _FakeLiveRestClient([
      SessionHistoryPage(
        items: [
          SessionHistoryItem(
            machineId: 'm-win',
            machineName: 'Win-Desktop',
            agent: 'codex',
            sessionId: 's-work-1',
            title: '实时流向重构',
            models: const ['gpt-5.4'],
            metrics: const UsageMetrics(realUsage: 320000, avgTps: 88.5),
          ),
        ],
        total: 1,
        limit: 30,
        offset: 0,
      ),
      SessionHistoryPage(
        items: [
          SessionHistoryItem(
            machineId: 'm-win',
            machineName: 'Win-Desktop',
            agent: 'codex',
            sessionId: 's-work-1',
            title: '实时流向重构',
            models: const ['gpt-5.4'],
            metrics: const UsageMetrics(realUsage: 510000, avgTps: 112.0),
          ),
        ],
        total: 1,
        limit: 30,
        offset: 0,
      ),
    ]);

    final container = ProviderContainer(
      overrides: [
        activeConnectionProvider.overrideWithValue(
          const ActiveConnection(
            mode: ConnectionMode.online,
            baseUrl: 'https://example.test',
            apiKey: 'k-test',
            isReady: true,
          ),
        ),
        sessionHistoryRepositoryProvider.overrideWith(
          (ref) => SessionHistoryRepository(
            ref,
            clientFactory: (_, __) => fakeClient,
            liveDebounce: Duration.zero,
            liveMinInterval: Duration.zero,
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final repo = container.read(sessionHistoryRepositoryProvider.notifier);
    // 模拟用户在历史页设置了筛选条件
    await repo.setQuery(const SessionHistoryQueryState(query: 'custom-filter'));
    final beforeQuery = container.read(sessionHistoryRepositoryProvider).query;
    expect(beforeQuery.query, 'custom-filter');

    // 静默刷新实时遥测：不触发 loading，不破坏历史筛选，但 liveItems 与 effectiveLiveItems 拿到了最新 TPS 与用量
    await repo.refreshLiveMetrics(force: true);
    final after = container.read(sessionHistoryRepositoryProvider);
    expect(after.loading, isFalse);
    expect(after.query.query, 'custom-filter');
    expect(after.liveItems.single.metrics.realUsage, 510000);
    expect(after.liveItems.single.metrics.avgTps, 112.0);
    expect(after.effectiveLiveItems.first.metrics.realUsage, 510000);
  });

  testWidgets('SessionsPage 收到 usage_updated 实时信号后自动刷新 TPS 与 Token 用量',
      (tester) async {
    tester.view.physicalSize = const Size(1360, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    SharedPreferences.setMockInitialValues(const {});
    final prefs = await SharedPreferences.getInstance();

    final initialHistory = sampleHistory();
    final updatedHistory = [
      initialHistory[0],
      SessionHistoryItem(
        machineId: 'm-win',
        machineName: 'Win-Desktop',
        agent: 'codex',
        sessionId: 's-work-1',
        title: '重构会话页流向拓扑组件',
        cwd: '/work/agent-status',
        models: const ['gpt-5.4'],
        subagentCount: 2,
        metrics: const UsageMetrics(
          realUsage: 640000,
          cacheHitRate: 0.92,
          avgTps: 136.0,
          avgTtftMs: 820,
        ),
      ),
      initialHistory[2],
    ];

    final snap = StatusSnapshot(
      connected: true,
      machines: sampleMachines(),
      sessions: sampleSessions(),
    );

    late _SignalTrackingHistoryRepo historyRepo;
    late WidgetRef capturedRef;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
          activeConnectionProvider.overrideWithValue(
            const ActiveConnection(
              mode: ConnectionMode.online,
              baseUrl: 'https://example.test',
              apiKey: 'k-test',
              isReady: true,
            ),
          ),
          statusRepositoryProvider.overrideWith(
            (ref) => _FixedStatusRepo(ref, snap),
          ),
          sessionHistoryRepositoryProvider.overrideWith((ref) {
            historyRepo =
                _SignalTrackingHistoryRepo(ref, initialHistory, updatedHistory);
            return historyRepo;
          }),
          todayOverviewUsageProvider.overrideWith(
            (ref) => _NoopTodayRepo(ref),
          ),
          quotaRepositoryProvider.overrideWith(
            (ref) => _FixedQuotaRepo(ref, sampleQuotas()),
          ),
        ],
        child: Consumer(
          builder: (context, ref, _) {
            capturedRef = ref;
            return MediaQuery(
              data: const MediaQueryData(
                size: Size(1360, 860),
                disableAnimations: true,
              ),
              child: MaterialApp(
                theme: QingyaTheme.dark(),
                home: const SessionsPage(),
              ),
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('71.1'), findsOneWidget); // (78.2 + 64.0) / 2 -> 71.1

    // 模拟 WebSocket 推送 usage_updated 实时用量变更信号
    capturedRef.read(usageUpdateSignalProvider.notifier).state =
        const UsageUpdateSignal(seq: 1, machineId: 'm-win', accepted: 2);
    await tester.pumpAndSettle();

    expect(historyRepo.scheduleCount, 1);
    expect(find.text('100'), findsOneWidget); // (136.0 + 64.0) / 2 -> 100
    expect(find.text('640k'), findsOneWidget);

    // 验证定时轮询（5 秒工作态周期）会自动推进刷新且销毁时不残留未取消计时器
    final countBeforePoll = historyRepo.liveRefreshCount;
    await tester.pump(const Duration(seconds: 6));
    expect(historyRepo.liveRefreshCount, greaterThan(countBeforePoll));
  });

  testWidgets('开启动效后深浅双主题连续多帧渲染中枢呼吸与光学流光零异常且安全释放 Ticker',
      (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final vm = buildSessionFlowViewModel(
      sessions: sampleSessions(),
      machines: sampleMachines(),
      childCountByParent: const {'m-win|codex|s-work-1': 2},
      historyItems: sampleHistory(),
      targetMode: SessionFlowTargetMode.model,
      quotas: sampleQuotas(),
    );

    for (final theme in [QingyaTheme.dark(), QingyaTheme.light()]) {
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(1440, 900),
            disableAnimations: false,
          ),
          child: MaterialApp(
            theme: theme,
            home: Scaffold(
              body: SessionLiveFlowPanel(
                viewModel: vm,
                targetMode: SessionFlowTargetMode.model,
                availableHeight: 820,
                onSelectSession: (_) {},
              ),
            ),
          ),
        ),
      );
      // 推进多帧覆盖测量、曲线缓存、呼吸周期与双包光子流动
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(tester.takeException(), isNull);
    }

    // 卸载组件确认 Ticker 与时钟资源完全释放
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  group('多会话场景：一屏锁定、已完成折叠、独立滚动与侧边分布式汇流', () {
    test('computeDistributedDockYs 保持自上而下严格保序且约束在中枢腰部范围内', () {
      // 1. 单节点居中落点
      expect(
        computeDistributedDockYs(
          portYs: const [120],
          hubCenterY: 400,
          hubHeight: 240,
        ),
        [400.0],
      );

      // 2. 多节点乱序输入仍严格按实际端口纵坐标保序分布（绝不交叉）
      final docks = computeDistributedDockYs(
        portYs: const [520, 180, 350, 260, 440],
        hubCenterY: 360,
        hubHeight: 240,
      );
      expect(docks[1], lessThan(docks[3])); // 180 < 260
      expect(docks[3], lessThan(docks[2])); // 260 < 350
      expect(docks[2], lessThan(docks[4])); // 350 < 440
      expect(docks[4], lessThan(docks[0])); // 440 < 520
      for (final y in docks) {
        expect((y - 360).abs(), lessThanOrEqualTo(240 * 0.27 + 0.1));
      }

      // 3. 滚动通道模式下连续映射至汇流排
      final scrolledDocks = computeDistributedDockYs(
        portYs: const [100, 360, 620],
        hubCenterY: 360,
        hubHeight: 240,
        laneViewport: const Rect.fromLTWH(0, 100, 300, 520),
        isScrollable: true,
      );
      expect(scrolledDocks[1], closeTo(360, 0.01));
      expect(scrolledDocks[0], lessThan(scrolledDocks[1]));
      expect(scrolledDocks[2], greaterThan(scrolledDocks[1]));
    });

    testWidgets(
      '16 条会话自动切换紧凑密度并折叠已完成分组，独立滚动左右通道时中枢卡片纹丝不动',
      (tester) async {
        const vp = Size(1280, 800);
        tester.view.physicalSize = vp;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues(const {'demo_mode': true});
        final prefs = await SharedPreferences.getInstance();

        final manySessions = <Session>[];
        final manyHistory = <SessionHistoryItem>[];
        final models = [
          'claude-opus-4-6',
          'claude-sonnet-4-6',
          'gpt-5.4',
          'gemini-3.1-pro',
          'deepseek-v4',
          'qwen-3-coder',
          'kimi-k2',
          'glm-5',
        ];
        for (var i = 0; i < 16; i++) {
          final state = i < 2
              ? SessionState.confirm
              : (i < 7 ? SessionState.working : SessionState.done);
          final agent = i.isEven ? 'codex' : 'claude';
          final sid = 's-many-$i';
          manySessions.add(
            Session(
              machineId: i.isEven ? 'm-win' : 'm-mac',
              machineName: i.isEven ? 'Win-Desktop' : 'MacBook-Pro',
              agent: agent,
              sessionId: sid,
              displayName: '多会话压测任务 #$i',
              message: '',
              cwd: '/work/proj-${i % 4}',
              state: state,
              startedAt: now.subtract(Duration(minutes: 20 - i)),
              updatedAt: now.subtract(Duration(seconds: i * 10)),
              realUsage: 120000 + i * 25000,
            ),
          );
          manyHistory.add(
            SessionHistoryItem(
              machineId: i.isEven ? 'm-win' : 'm-mac',
              machineName: i.isEven ? 'Win-Desktop' : 'MacBook-Pro',
              agent: agent,
              sessionId: sid,
              title: '多会话压测任务 #$i',
              cwd: '/work/proj-${i % 4}',
              models: [models[i % models.length]],
              metrics: UsageMetrics(
                realUsage: 120000 + i * 25000,
                avgTps: state == SessionState.working ? 72.0 + i * 3 : null,
                cacheHitRate: 0.88,
                avgTtftMs: 950,
              ),
            ),
          );
        }

        final snap = StatusSnapshot(
          connected: true,
          machines: sampleMachines(),
          sessions: manySessions,
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              statusRepositoryProvider.overrideWith(
                (ref) => _FixedStatusRepo(ref, snap),
              ),
              sessionHistoryRepositoryProvider.overrideWith(
                (ref) => _FixedHistoryRepo(ref, manyHistory),
              ),
              quotaRepositoryProvider.overrideWith(
                (ref) => _FixedQuotaRepo(ref, sampleQuotas()),
              ),
            ],
            child: MediaQuery(
              data: const MediaQueryData(
                size: vp,
                disableAnimations: true,
              ),
              child: MaterialApp(
                theme: QingyaTheme.dark(),
                home: const SessionsPage(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 1. 已完成（9 条）默认自动折叠成底部汇总分组卡，不挤占实时活流通道
        expect(find.text('已完成 · 9 条'), findsOneWidget);
        expect(find.text('多会话压测任务 #0'), findsOneWidget);
        expect(find.text('多会话压测任务 #15'), findsNothing);

        // 2. 记录中枢标题初始中心坐标
        final hubBefore = tester.getCenter(find.text('轻芽会话中枢'));
        expect(hubBefore.dy, inInclusiveRange(vp.height * 0.34, vp.height * 0.62));

        // 3. 点击展开已完成分组，所有已完成会话内联呈现，且左栏可独立滚动而中枢不动
        await tester.tap(find.text('已完成 · 9 条'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('已完成 · 9 条 · 收起'), findsOneWidget);

        // 在左栏区域向上拖拽滚动
        final leftScroll = find.byType(SingleChildScrollView).first;
        await tester.drag(leftScroll, const Offset(0, -320));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final hubAfterScroll = tester.getCenter(find.text('轻芽会话中枢'));
        expect(hubAfterScroll.dx, closeTo(hubBefore.dx, 0.5));
        expect(hubAfterScroll.dy, closeTo(hubBefore.dy, 0.5));
      },
    );
  });
}
