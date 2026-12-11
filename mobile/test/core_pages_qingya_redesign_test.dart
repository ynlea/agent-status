import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/history_repository.dart';
import 'package:qingya/data/repo/quota_repository.dart';
import 'package:qingya/data/repo/session_history_repository.dart';
import 'package:qingya/data/repo/status_repository.dart';
import 'package:qingya/data/repo/upgrade_repository.dart';
import 'package:qingya/data/repo/usage_repository.dart';
import 'package:qingya/domain/mcp_models.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/pages/devices_page.dart';
import 'package:qingya/ui/pages/home_page.dart';
import 'package:qingya/ui/pages/quotas_page.dart';
import 'package:qingya/ui/pages/request_records_page.dart';
import 'package:qingya/ui/pages/sessions_page.dart';
import 'package:qingya/ui/pages/sprout_garden_page.dart';
import 'package:qingya/ui/widgets/charts/device_activity_strip.dart';
import 'package:qingya/ui/widgets/common/dashboard_card.dart';
import 'package:qingya/ui/widgets/quota_section.dart';
import 'package:qingya/ui/widgets/session_card.dart';
import 'package:qingya/ui/widgets/session_live_flow_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FixedStatusRepo extends StatusRepository {
  _FixedStatusRepo(super.ref, StatusSnapshot initial) {
    state = initial;
  }

  @override
  Future<void> refresh() async {}

  @override
  Future<void> softRefresh() async {}
}

class _FixedTodayRepo extends TodayOverviewRepository {
  _FixedTodayRepo(super.ref, TodayOverviewUsage data) {
    state = AsyncData(data);
  }

  @override
  Future<void> refresh({bool silent = false}) async {}
}

class _NoopHistoryRepo extends SessionHistoryRepository {
  _NoopHistoryRepo(super.ref);

  @override
  Future<void> ensureLoaded() async {}

  @override
  Future<void> refresh({bool reset = false}) async {}
}

class _NoopUpgradeRepo extends UpgradeRepository {
  _NoopUpgradeRepo(super.ref);

  @override
  Future<void> syncFromServer({bool silent = false}) async {}
}

class _FixedQuotaRepo extends QuotaRepository {
  _FixedQuotaRepo(super.ref, QuotaState initial) {
    state = initial;
  }

  @override
  Future<void> refresh({bool silent = false}) async {}
}

void main() {
  testWidgets(
    'Desktop HomePage renders Qingya channel ribbon, dashed dividers, and micro-pulse device bars cleanly',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues(const {'demo_mode': true});
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now();

      final statusSnap = StatusSnapshot(
        connected: true,
        machines: [
          Machine(
            machineId: 'm-mac',
            machineName: 'MacBook-Pro',
            platform: 'darwin',
            arch: 'arm64',
            version: 'v0.7.0',
            online: true,
            lastSeenAt: now,
          ),
          Machine(
            machineId: 'm-linux',
            machineName: 'Build-Box',
            platform: 'linux',
            arch: 'amd64',
            version: 'v0.7.0',
            online: false,
            lastSeenAt: now.subtract(const Duration(hours: 2)),
          ),
        ],
        sessions: [
          Session(
            machineId: 'm-mac',
            machineName: 'MacBook-Pro',
            agent: 'codex',
            sessionId: 's-confirm',
            displayName: '核对发布脚本改动',
            message: '',
            cwd: '/work/agent-status',
            state: SessionState.confirm,
            attentionReason: '等待确认写入配置',
            startedAt: now.subtract(const Duration(minutes: 8)),
            updatedAt: now,
            realUsage: 420000,
          ),
        ],
      );

      final today = TodayOverviewUsage(
        summary: const UsageSummary(
          from: null,
          to: null,
          metrics: UsageMetrics(
            realUsage: 1500000,
            inputTokens: 1200000,
            outputTokens: 300000,
            eventCount: 28,
            estimatedCostUsd: 3.45,
            priced: true,
            cacheHitRate: 0.88,
          ),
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
              key: 'codex',
              metrics: UsageMetrics(realUsage: 900000, eventCount: 18),
            ),
            UsageBreakdownGroup(
              key: 'claude',
              metrics: UsageMetrics(realUsage: 600000, eventCount: 10),
            ),
          ],
        ),
        machineHourly12: const {
          'm-mac': [0, 0, 120, 450, 800, 320, 0, 0, 640, 920, 410, 180],
          'm-linux': [0, 0, 0, 0, 120, 0, 0, 0, 0, 0, 0, 0],
        },
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPrefsProvider.overrideWithValue(prefs),
            statusRepositoryProvider.overrideWith(
              (ref) => _FixedStatusRepo(ref, statusSnap),
            ),
            todayOverviewUsageProvider.overrideWith(
              (ref) => _FixedTodayRepo(ref, today),
            ),
            sessionHistoryRepositoryProvider.overrideWith(_NoopHistoryRepo.new),
          ],
          child: MaterialApp(
            theme: QingyaTheme.light(),
            home: const HomePage(),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);

      expect(find.text('1 待确认'), findsWidgets);
      expect(find.text('立即处理'), findsOneWidget);
      expect(find.byType(QingyaDashedDivider), findsWidgets);
      expect(find.byType(DeviceMiniActivityBar), findsWidgets);
    },
  );

  testWidgets(
    'Desktop SessionsPage shows frameless pulse bar and compact Qingya SessionCard',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues(const {'demo_mode': true});
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now();

      final statusSnap = StatusSnapshot(
        connected: true,
        machines: [
          Machine(
            machineId: 'm-1',
            machineName: 'MacBook-Pro',
            platform: 'darwin',
            arch: 'arm64',
            version: 'v0.7.0',
            online: true,
            lastSeenAt: now,
          ),
        ],
        sessions: [
          Session(
            machineId: 'm-1',
            machineName: 'MacBook-Pro',
            agent: 'codex',
            sessionId: 's-1',
            displayName: '优化总览与会话卡片样式',
            message: '',
            cwd: '/work/agent-status',
            state: SessionState.working,
            startedAt: now.subtract(const Duration(minutes: 12)),
            updatedAt: now,
            realUsage: 820000,
          ),
          Session(
            machineId: 'm-1',
            machineName: 'MacBook-Pro',
            agent: 'claude',
            sessionId: 's-2',
            displayName: '等待确认部署变更',
            message: '',
            cwd: '/work/agent-status',
            state: SessionState.confirm,
            startedAt: now.subtract(const Duration(minutes: 3)),
            updatedAt: now,
            realUsage: 180000,
          ),
        ],
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPrefsProvider.overrideWithValue(prefs),
            statusRepositoryProvider.overrideWith(
              (ref) => _FixedStatusRepo(ref, statusSnap),
            ),
            sessionHistoryRepositoryProvider.overrideWith(_NoopHistoryRepo.new),
          ],
          child: MaterialApp(
            theme: QingyaTheme.light(),
            home: const SessionsPage(),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);

      expect(find.text('个实时会话'), findsOneWidget);
      expect(find.text('累计用量'), findsOneWidget);
      expect(find.byType(QingyaDashedDivider), findsWidgets);
      expect(find.byType(SessionLiveFlowPanel), findsOneWidget);
      expect(find.text('轻芽会话中枢'), findsOneWidget);

      // 切回经典列表视图后，仍保持紧致 SessionCard 高度契约
      await tester.tap(find.text('列表'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);

      final cards = find.byType(SessionCard);
      expect(cards, findsNWidgets(2));
      expect(tester.getSize(cards.first).height, lessThan(160));
    },
  );

  testWidgets(
    'Desktop DevicesPage renders frameless fleet pulse bar, quick filters, and dashed rows',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues(const {'demo_mode': true});
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now();

      final statusSnap = StatusSnapshot(
        connected: true,
        machines: [
          Machine(
            machineId: 'm-online-active',
            machineName: 'Workstation-A',
            platform: 'darwin',
            arch: 'arm64',
            version: 'v0.7.0',
            online: true,
            lastSeenAt: now,
            mcpGateway: const MCPMachineSummary(
              enabled: true,
              state: 'running',
              listenAddr: '127.0.0.1:18790',
              upstreamCount: 3,
              configVersion: 1,
            ),
          ),
          Machine(
            machineId: 'm-offline',
            machineName: 'Archive-Server',
            platform: 'linux',
            arch: 'amd64',
            version: 'v0.7.0',
            online: false,
            lastSeenAt: now.subtract(const Duration(hours: 6)),
          ),
        ],
        sessions: [
          Session(
            machineId: 'm-online-active',
            machineName: 'Workstation-A',
            agent: 'codex',
            sessionId: 's-live',
            displayName: '正在构建镜像',
            message: '',
            cwd: '/work/agent-status',
            state: SessionState.working,
            startedAt: now.subtract(const Duration(minutes: 5)),
            updatedAt: now,
            realUsage: 350000,
          ),
        ],
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPrefsProvider.overrideWithValue(prefs),
            statusRepositoryProvider.overrideWith(
              (ref) => _FixedStatusRepo(ref, statusSnap),
            ),
            upgradeRepositoryProvider.overrideWith(_NoopUpgradeRepo.new),
            machinesTodayUsageProvider.overrideWith(
              (_) async => const {
                'Workstation-A': UsageMetrics(
                  realUsage: 1200000,
                  estimatedCostUsd: 2.1,
                  priced: true,
                ),
              },
            ),
          ],
          child: MaterialApp(
            theme: QingyaTheme.light(),
            home: const DevicesPage(),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);

      expect(find.text('1/2'), findsWidgets);
      expect(find.text('台在线'), findsOneWidget);
      expect(find.text('网关运行'), findsOneWidget);
      expect(find.text('Workstation-A'), findsOneWidget);
      expect(find.text('Archive-Server'), findsOneWidget);
      expect(find.text('接入更多设备'), findsOneWidget);
      expect(find.byType(QingyaDashedDivider), findsWidgets);

      // 切换至「在线」快筛：离线设备隐藏，在线设备保留
      await tester.tap(find.text('在线'));
      await tester.pump(const Duration(milliseconds: 450));
      expect(tester.takeException(), isNull);
      expect(find.text('Workstation-A'), findsOneWidget);
      expect(find.text('Archive-Server'), findsNothing);
    },
  );

  testWidgets(
    'Desktop QuotasPage renders frameless pulse bar, elevated AgentQuotaTiles, and attention filter cleanly',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues(const {'demo_mode': true});
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now();

      final quotaState = QuotaState(
        initialized: true,
        quotas: [
          AgentQuotaSnapshot(
            machineId: 'm1',
            machineName: 'Workstation-A',
            machineOnline: true,
            agent: 'codex',
            accountKey: 'dev@example.com',
            accountLabel: 'dev@example.com',
            planTier: 'Pro',
            status: 'ok',
            capturedAt: now,
            buckets: [
              QuotaBucket(
                id: '5h',
                label: '5h',
                window: '5h',
                windowMinutes: 300,
                remainingPct: 12.0,
                usedPct: 88.0,
                resetsAt: now.add(const Duration(hours: 2)),
              ),
            ],
          ),
          AgentQuotaSnapshot(
            machineId: 'm1',
            machineName: 'Workstation-A',
            machineOnline: true,
            agent: 'claude',
            accountKey: 'pro@example.com',
            accountLabel: 'pro@example.com',
            planTier: 'Max',
            status: 'ok',
            capturedAt: now,
            buckets: [
              QuotaBucket(
                id: '5h',
                label: '5h',
                window: '5h',
                windowMinutes: 300,
                remainingPct: 86.0,
                usedPct: 14.0,
                resetsAt: now.add(const Duration(hours: 4)),
              ),
            ],
          ),
        ],
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPrefsProvider.overrideWithValue(prefs),
            quotaRepositoryProvider.overrideWith(
              (ref) => _FixedQuotaRepo(ref, quotaState),
            ),
          ],
          child: MaterialApp(
            theme: QingyaTheme.light(),
            home: const QuotasPage(),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);

      expect(find.text('个订阅账号'), findsOneWidget);
      expect(find.byType(AgentQuotaTile), findsNWidgets(2));
      expect(find.byType(QingyaDashedDivider), findsNWidgets(2));

      // 切换至「需关注」快筛：仅保留低余量账号
      await tester.tap(find.text('需关注').last);
      await tester.pump(const Duration(milliseconds: 450));
      expect(tester.takeException(), isNull);
      expect(find.byType(AgentQuotaTile), findsOneWidget);
      expect(find.text('dev@example.com · Workstation-A'), findsOneWidget);
      expect(find.text('pro@example.com · Workstation-A'), findsNothing);
    },
  );

  testWidgets(
    'QuotasPage config modal hides selected agent and houses unlogged diagnostics cleanly',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues(const {'demo_mode': true});
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now();

      final quotaState = QuotaState(
        initialized: true,
        quotas: [
          AgentQuotaSnapshot(
            machineId: 'm1',
            machineName: '笔记本#公司',
            machineOnline: true,
            agent: 'antigravity',
            accountKey: 'dev@example.com',
            accountLabel: 'dev@example.com',
            status: 'ok',
            capturedAt: now,
            buckets: [
              QuotaBucket(
                id: '5h',
                label: '5h',
                window: '5h',
                windowMinutes: 300,
                remainingPct: 90.0,
                usedPct: 10.0,
                resetsAt: now.add(const Duration(hours: 3)),
              ),
            ],
          ),
          AgentQuotaSnapshot(
            machineId: 'm1',
            machineName: '笔记本#公司',
            machineOnline: true,
            agent: 'copilot',
            accountKey: 'user:ynlea',
            accountLabel: 'ynlea',
            planTier: 'individual',
            status: 'ok',
            capturedAt: now,
            buckets: [
              QuotaBucket(
                id: 'monthly',
                label: '每月',
                window: 'monthly',
                remainingPct: 0.0,
                usedPct: 100.0,
                resetsAt: now.add(const Duration(days: 20)),
              ),
            ],
          ),
        ],
        diagnostics: const {
          'm1': [
            QuotaDiagnostic(
              agent: 'claude',
              installed: true,
              loggedIn: false,
              status: 'not_logged_in',
              message: '未检测到登录凭证',
            ),
            QuotaDiagnostic(
              agent: 'codex',
              installed: true,
              loggedIn: false,
              status: 'not_logged_in',
              message: '未登录账号',
            ),
          ],
        },
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPrefsProvider.overrideWithValue(prefs),
            quotaRepositoryProvider.overrideWith(
              (ref) => _FixedQuotaRepo(ref, quotaState),
            ),
          ],
          child: MaterialApp(
            theme: QingyaTheme.light(),
            home: const QuotasPage(),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);

      // 主页面仅展示已登录代理卡片，未登录诊断不再占据主页面底部。
      expect(find.byType(AgentQuotaTile), findsNWidgets(2));
      expect(find.textContaining('已安装但未登录'), findsNothing);

      // 点击顶部「显示配置」按钮打开弹窗。
      await tester.tap(find.byTooltip('显示配置'));
      await tester.pumpAndSettle();
      expect(find.text('订阅额度显示配置'), findsOneWidget);
      expect(find.text('已安装但未登录 / 未启用的代理（2 项）'), findsOneWidget);

      // 在弹窗中展开未登录代理诊断。
      await tester.tap(find.text('已安装但未登录 / 未启用的代理（2 项）'));
      await tester.pumpAndSettle();
      expect(find.text('未检测到登录凭证'), findsOneWidget);

      // 在弹窗中关闭 Copilot CLI 展示，验证主页面同步隐藏且脉搏栏提示已隐藏数量。
      await tester.tap(find.text('Copilot CLI').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();

      expect(find.byType(AgentQuotaTile), findsOneWidget);
      expect(find.text('已隐藏 1 项'), findsOneWidget);
      expect(prefs.getStringList('quota_hidden_agents'), ['copilot']);

      // 点击「已隐藏 1 项」再次打开配置并恢复全部显示。
      await tester.tap(find.text('已隐藏 1 项'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全部显示'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();

      expect(find.byType(AgentQuotaTile), findsNWidgets(2));
      expect(find.text('已隐藏 1 项'), findsNothing);
    },
  );

  testWidgets(
    'Desktop RequestRecordsPage and SproutGardenPage render Qingya styling cleanly without overflow',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues(const {'demo_mode': true});
      final prefs = await SharedPreferences.getInstance();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
          child: MaterialApp(
            theme: QingyaTheme.light(),
            home: const RequestRecordsPage(),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);
      expect(find.byType(QingyaDashedDivider), findsWidgets);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
          child: MaterialApp(
            theme: QingyaTheme.light(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: child!,
            ),
            home: const SproutGardenPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('温室'), findsOneWidget);
      expect(find.text('图鉴'), findsOneWidget);
      expect(find.text('装扮'), findsOneWidget);
      expect(find.text('日历'), findsOneWidget);
      expect(find.text('精选花架'), findsOneWidget);
      expect(find.byType(QingyaDashedDivider), findsWidgets);

      await tester.tap(find.text('图鉴'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('品种图鉴'), findsOneWidget);
    },
  );
}
