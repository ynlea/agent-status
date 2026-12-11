import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/quota_repository.dart';
import 'package:qingya/data/repo/session_history_repository.dart';
import 'package:qingya/data/repo/status_repository.dart';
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
    test('按模型聚合会关联历史模型、订阅额度余量与实时并发吞吐', () {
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
      expect(vm.hub.heroValue, '142'); // 78.2 + 64.0 >= 100 -> 142
      expect(vm.hub.avgCacheHitRate, isNotNull);
      expect(vm.hub.avgTtftMs, isNotNull);

      final opus =
          vm.rightTargets.firstWhere((t) => t.title == 'claude-opus-4-6');
      expect(opus.quotaRemainingPct, 62);
      expect(opus.hasConfirmOnly, isTrue);

      final gpt = vm.rightTargets.firstWhere((t) => t.title == 'gpt-5.4');
      expect(gpt.quotaRemainingPct, 78);
      expect(gpt.hasWorking, isTrue);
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
}
