import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/app.dart';
import 'package:qingya/data/api/rest_client.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/mcp_repository.dart';
import 'package:qingya/domain/mcp_models.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/pages/mcp_gateway_page.dart';
import 'package:qingya/ui/pages/session_detail_page.dart';
import 'package:qingya/ui/pages/usage_page.dart';
import 'package:qingya/ui/widgets/mcp/mcp_editors.dart';
import 'package:qingya/ui/widgets/mcp/mcp_linkage_cards.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('MCP domain models & wire contract parity', () {
    test('MCPConfigSnapshot, Machine.mcpGateway and command payload serialize accurately', () {
      final rawConfig = <String, dynamic>{
        'version': 7,
        'settings': {
          'default_server_key': 'qingya',
          'default_listen_port': 18790,
          'default_enabled': true,
          'tool_name_budget': 52,
          'idle_stop_minutes': 10,
          'session_idle_minutes': 30,
          'call_idle_timeout_sec': 300,
          'call_log_retention_days': 30,
          'record_call_payloads': true,
          'freeze_session_tools': true,
          'drain_timeout_sec': 15,
        },
        'upstreams': [
          {
            'id': 'local-rag',
            'scope': 'global',
            'title': '本地知识库',
            'transport': 'streamable_http',
            'url': 'http://127.0.0.1:19801/mcp',
            'headers': {'Authorization': 'Bearer \${secret:RAG_TOKEN}'},
            'share_scope': 'global',
            'sleep_policy': 'on_demand',
            'idle_sleep_sec': 600,
            'enabled': true,
            'managed': {
              'enabled': true,
              'runtime': 'python',
              'command': 'python3',
              'args': ['-m', 'rag'],
              'ready_url': 'http://127.0.0.1:19801/health',
            },
          },
        ],
        'projects': [
          {
            'id': 'agent-status',
            'name': 'Qingya',
            'description': 'Primary repo',
            'note': 'UI only',
            'color': '#159A6E',
            'disabled_tools': ['github__delete_repo'],
          },
        ],
        'device_overrides': [
          {
            'machine_id': 'm-linux',
            'enabled': true,
            'listen_host': '127.0.0.1',
            'listen_port': 18792,
            'server_key': 'qingya',
            'project_roots': {'agent-status': '/srv/agent-status'},
            'upstream_overrides': {
              'global/local-rag': {
                'enabled': true,
                'cwd': '/srv/rag',
                'env': {'MODE': 'prod'},
              },
            },
          },
        ],
        'entry_tokens': [
          {
            'id': 'tok-1',
            'name': 'default',
            'token_suffix': '···9f1a',
            'is_default': true,
          },
        ],
        'tool_overrides': [
          {
            'service_id': 'global/local-rag',
            'original_tool_name': 'semantic_search',
            'scope_type': 'client',
            'scope_id': 'claude-code',
            'alias_suffix': 'rag_find',
            'description': 'Compact search description',
          },
        ],
        'secrets': [
          {
            'name': 'RAG_TOKEN',
            'scope': 'global',
            'masked_hint': 'sk-···4a1b',
            'has_value': true,
          },
        ],
      };

      final snap = MCPConfigSnapshot.fromJson(rawConfig);
      expect(snap.version, 7);
      expect(snap.settings.defaultListenPort, 18790);
      expect(snap.settings.toolNameBudget, 52);
      expect(snap.upstreams.single.managed?.runtime, kMCPManagedRuntimePython);
      expect(snap.projects.single.disabledTools, ['github__delete_repo']);
      expect(
        snap.deviceOverrides.single.upstreamOverrides['global/local-rag']?.cwd,
        '/srv/rag',
      );
      expect(snap.entryTokens.single.token, isEmpty);
      expect(snap.secrets.single.maskedHint, 'sk-···4a1b');
      expect(snap.toolOverrides.single.scopeId, 'claude-code');

      // Machine backward-compatibility (without and with mcp_gateway)
      final legacyMachine = Machine.fromJson({
        'machine_id': 'm-legacy',
        'machine_name': 'Legacy',
        'platform': 'linux',
        'online': true,
      });
      expect(legacyMachine.mcpGateway, isNull);

      final gwMachine = Machine.fromJson({
        'machine_id': 'm-gw',
        'machine_name': 'DevBox',
        'platform': 'linux',
        'online': true,
        'mcp_gateway': {
          'enabled': true,
          'state': 'running',
          'listen_addr': '127.0.0.1:18790',
          'active_sessions': 2,
          'in_flight_calls': 1,
          'estimated_tokens': 1420,
          'total_memory_bytes': 64 * 1024 * 1024,
        },
      });
      expect(gwMachine.mcpGateway?.isRunning, isTrue);
      expect(gwMachine.mcpGateway?.activeSessions, 2);
      expect(
        mcpUpgradeDrainWarningText([gwMachine]),
        contains('2 个活跃 MCP 会话'),
      );
      expect(
        mcpUpgradeDrainWarningText([gwMachine]),
        contains('15 秒'),
      );
      expect(mcpUpgradeDrainWarningText([legacyMachine]), isEmpty);

      // CommandPayload wraps nested `mcp` object
      const cmdPayload = MCPCommandPayload(
        client: 'codex',
        serverKey: 'qingya',
        archiveOldMcps: true,
      );
      final encoded = cmdPayload.toCommandPayload();
      expect(encoded['mcp'], isA<Map<String, dynamic>>());
      expect((encoded['mcp'] as Map)['client'], 'codex');
      expect((encoded['mcp'] as Map)['server_key'], 'qingya');
      expect((encoded['mcp'] as Map)['archive_old_mcps'], isTrue);
    });

    test('All 16 preset client IDs have display names and valid slug validation works', () {
      expect(kMCPPresetClientIds.length, 16);
      for (final id in kMCPPresetClientIds) {
        expect(mcpClientDisplayName(id), isNotEmpty);
      }
      expect(validMcpSlug('context7'), isTrue);
      expect(validMcpSlug('global'), isFalse);
      expect(validMcpSlug('-bad'), isFalse);
      expect(validMcpSlug('BadUpper'), isFalse);
    });
  });

  group('MCP Gateway Page — Desktop full management vs Mobile capability boundary', () {
    Future<void> pumpApp(
      WidgetTester tester, {
      required Size size,
      bool demoMode = true,
    }) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues(
        demoMode ? const {'demo_mode': true} : const {},
      );
      final prefs = await SharedPreferences.getInstance();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
          child: const QingyaApp(),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets(
      'Desktop sidebar opens /gateway and renders redesigned 4 tabs, one-click import, detail sheet, and settings drawer',
      (tester) async {
        await pumpApp(tester, size: const Size(1280, 820));

        // 桌面侧栏应展示独立的「网关」入口
        final gatewayNav = find.text('网关');
        expect(gatewayNav, findsOneWidget);
        await tester.tap(gatewayNav);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(McpGatewayPage), findsOneWidget);

        // Tab 0（默认首页）：统一的「服务」列表 + 顶部设备切换器 + 一键导入 + 待更新提示条
        expect(find.text('一键导入'), findsOneWidget);
        expect(find.text('添加服务'), findsOneWidget);
        expect(find.text('全部休眠'), findsOneWidget);
        expect(find.text('立即更新对话'), findsOneWidget);
        expect(find.text('手机端为快捷控台'), findsNothing);

        // 点击待更新对话提示立即生效
        await tester.tap(find.text('立即更新对话'));
        await tester.pumpAndSettle();
        expect(find.text('立即更新对话'), findsNothing);

        // 点击「一键导入」弹出多渠道聚合导入向导，导入后服务原地立刻出现在服务列表里
        await tester.tap(find.text('一键导入'));
        await tester.pumpAndSettle();
        expect(find.text('一键导入本机配置'), findsOneWidget);
        expect(find.text('Linear 议题'), findsOneWidget);
        expect(find.text('本地 SQLite 查询'), findsOneWidget);
        await tester.tap(find.text('确认导入 (3)'));
        await tester.pumpAndSettle();
        expect(find.text('Linear 议题'), findsOneWidget);
        expect(find.text('本地 SQLite 查询'), findsOneWidget);

        // 点开「Context7 文档库」打开服务详情抽屉，进入工具覆写与试跑弹层
        await tester.tap(find.text('Context7 文档库'));
        await tester.pumpAndSettle();
        expect(find.text('测试连接'), findsOneWidget);
        expect(find.text('本机覆写'), findsOneWidget);
        expect(find.text('context7__find_lib'), findsOneWidget);
        await tester.tap(find.text('context7__find_lib'));
        await tester.pumpAndSettle();
        expect(find.text('暴露工具名与长度预算'), findsOneWidget);
        expect(find.text('单工具试跑 (mcp_test_tool)'), findsOneWidget);
        await tester.tap(find.byIcon(Icons.close_rounded).last);
        await tester.pumpAndSettle();
        await tester.tap(find.byIcon(Icons.close_rounded).last);
        await tester.pumpAndSettle();

        // 打开右上角「网关设置」抽屉：查看常规/密钥/令牌/设备（且包含导入抽离的脱敏密钥）
        await tester.tap(find.byTooltip('网关设置（端口、密钥与令牌）'));
        await tester.pumpAndSettle();
        expect(find.text('网关设置'), findsOneWidget);
        await tester.tap(find.textContaining('密钥 ('));
        await tester.pumpAndSettle();
        expect(find.text('新增密钥'), findsOneWidget);
        expect(find.textContaining('sk-···9f2a'), findsOneWidget);
        await tester.tap(find.textContaining('令牌 ('));
        await tester.pumpAndSettle();
        expect(find.text('新建令牌'), findsOneWidget);
        await tester.tap(find.byIcon(Icons.close_rounded).last);
        await tester.pumpAndSettle();

        // Tab 1: 客户端（已安装置顶、未安装默认折叠、支持快照回滚）
        await tester.tap(find.text('客户端'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('重新检测'), findsOneWidget);
        expect(find.text('快照回滚'), findsOneWidget);
        expect(find.text('Claude Code'), findsWidgets);
        expect(find.textContaining('未检测到的其他客户端'), findsOneWidget);

        // Tab 2: 项目（含行内本机目录映射按钮）
        await tester.tap(find.textContaining('项目'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('新建项目'), findsOneWidget);
        expect(find.text('改目录'), findsWidgets);

        // Tab 3: 调用（脱敏详情与重放）
        await tester.tap(find.text('调用'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final callRow = find.text('context7__find_lib').last;
        await tester.ensureVisible(callRow);
        await tester.tap(callRow);
        await tester.pumpAndSettle();
        expect(find.text('已脱敏'), findsOneWidget);
        expect(find.text('重新执行'), findsOneWidget);
      },
    );

    testWidgets(
      'Mobile enforces capability boundary while keeping view/toggle/sleep/detail/replay working',
      (tester) async {
        await pumpApp(tester, size: const Size(390, 844));

        // 手机端底部栏保持 4 项整洁，不含第 5 项「网关」
        expect(find.text('总览'), findsWidgets);
        expect(find.text('设备'), findsWidgets);
        await tester.tap(find.text('设备').last);
        await tester.pumpAndSettle();

        // 设备页展示紧凑 MCP 网关徽章与快捷入口
        expect(find.text('MCP 网关 ›'), findsOneWidget);
        expect(find.textContaining('MCP :18790'), findsWidgets);

        // 进入手机端网关页
        await tester.tap(find.text('MCP 网关 ›'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(McpGatewayPage), findsOneWidget);

        // Tab 0（服务）：手机端保留全部休眠与服务开关，隐藏一键导入/添加服务，展示轻量手机端说明
        expect(find.text('手机端为快捷控台'), findsOneWidget);
        expect(find.text('全部休眠'), findsOneWidget);
        expect(find.text('一键导入'), findsNothing);
        expect(find.text('添加服务'), findsNothing);
        expect(find.byType(Switch), findsWidgets);

        // Tab 1（客户端）：手机端隐藏重新检测与导入，保留快照回滚查看
        await tester.tap(find.text('客户端'));
        await tester.pumpAndSettle();
        expect(find.text('客户端写入请在桌面端操作'), findsOneWidget);
        expect(find.text('重新检测'), findsNothing);
        expect(find.text('快照回滚'), findsOneWidget);

        // Tab 2（项目）：手机端隐藏新建项目
        await tester.tap(find.textContaining('项目'));
        await tester.pumpAndSettle();
        expect(find.text('项目编辑请在桌面端操作'), findsOneWidget);
        expect(find.text('新建项目'), findsNothing);

        // Tab 3（调用）：支持查看脱敏明细并触发重放
        await tester.tap(find.text('调用'));
        await tester.pumpAndSettle();
        final callItem = find.text('context7__find_lib').last;
        await tester.scrollUntilVisible(
          callItem,
          200,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.tap(callItem);
        await tester.pumpAndSettle();
        expect(find.text('已脱敏'), findsOneWidget);
        expect(find.text('重新执行'), findsOneWidget);
      },
    );

    testWidgets(
      'SessionDetailPage and UsagePage display linked MCP analytics cards cleanly',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues(const {'demo_mode': true});
        final prefs = await SharedPreferences.getInstance();

        // 1. 会话 s1 存在演示 MCP 调用，应展示「工具调用分布」卡片
        await tester.pumpWidget(
          ProviderScope(
            overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const SessionDetailPage(
                machineId: 'm-thinkbook',
                agent: 'claude',
                sessionId: 's1',
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await tester.scrollUntilVisible(
          find.text('工具调用分布'),
          250,
          scrollable: find.byType(Scrollable).first,
        );
        expect(find.text('工具调用分布'), findsOneWidget);

        // 2. 会话 s5 无 MCP 调用，应静默隐藏卡片且无报错
        await tester.pumpWidget(
          ProviderScope(
            overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const SessionDetailPage(
                machineId: 'm-thinkbook',
                agent: 'claude',
                sessionId: 's5',
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('工具调用分布'), findsNothing);

        // 3. 用量页应展示「网关工具调用分布」联动汇总卡
        await tester.pumpWidget(
          ProviderScope(
            overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const UsagePage(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await tester.scrollUntilVisible(
          find.text('网关工具调用分布'),
          300,
          scrollable: find.byType(Scrollable).first,
        );
        expect(find.text('网关工具调用分布'), findsOneWidget);
      },
    );

    testWidgets(
      'McpGatewayPage renders graceful empty state when unconfigured without crashing',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 760);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues(const {});
        final prefs = await SharedPreferences.getInstance();

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              mcpGatewayTabProvider.overrideWith((ref) => 0),
            ],
            child: MaterialApp(
              theme: QingyaTheme.dark(),
              home: const McpGatewayPage(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('还没有配置工具服务'), findsOneWidget);
      },
    );

    test('restoreSnapshot never forwards sha256Before as expected_sha256 and _runBusy absorbs errors by default', () async {
      SharedPreferences.setMockInitialValues(const {
        'base_url': 'http://127.0.0.1:18080',
        'api_key': 'test-key',
        'demo_mode': false,
      });
      final prefs = await SharedPreferences.getInstance();
      final fakeClient = _CapturingMcpRestClient();

      final container = ProviderContainer(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
          mcpGatewayRepositoryProvider.overrideWith(
            (ref) => _TestMcpGatewayRepository(ref, fakeClient),
          ),
        ],
      );
      addTearDown(container.dispose);

      final repo = container.read(mcpGatewayRepositoryProvider.notifier);
      const snap = MCPClientSnapshot(
        id: 'snap-42',
        client: 'codex',
        targetPath: '~/.codex/config.toml',
        sha256Before: 'deadbeef12345678',
      );

      final res = await repo.restoreSnapshot('m-linux', snap);
      expect(res?.ok, isTrue);
      final restoreCall = fakeClient.commands.firstWhere(
        (c) => c.type == 'mcp_restore_snapshot',
      );
      final mcpPayload = restoreCall.payload['mcp'] as Map<String, dynamic>;
      expect(mcpPayload['snapshot_id'], 'snap-42');
      // 绝不能误传备份文件的 sha256Before 作为当前磁盘文件的 CAS expected_sha256
      expect(mcpPayload.containsKey('expected_sha256'), isFalse);

      // 非弹窗型 _runBusy 操作报错时写入 state.error 而不抛出未捕获异常
      fakeClient.failNext = true;
      await repo.syncMachineConfig('m-linux');
      expect(container.read(mcpGatewayRepositoryProvider).error, isNotNull);
    });

    testWidgets(
      'Narrow 360px mobile overview, snapshot sheet, and upstream editor preserve fields without overflow',
      (tester) async {
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues(const {'demo_mode': true});
        final prefs = await SharedPreferences.getInstance();

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              mcpGatewayTabProvider.overrideWith((ref) => 0),
              mcpSelectedMachineIdProvider.overrideWith((ref) => 'm-thinkbook'),
            ],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const McpGatewayPage(initialMachineId: 'm-thinkbook'),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 活跃对话折叠条展开后在 360px 下不溢出
        final sessionsToggle = find.textContaining('活跃对话正连接此网关');
        await tester.ensureVisible(sessionsToggle);
        await tester.pumpAndSettle();
        await tester.tap(sessionsToggle);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 打开快照历史弹层在 360px 下不溢出
        final ctx = tester.element(find.byType(McpGatewayPage));
        final container = ProviderScope.containerOf(ctx);
        // 切至客户端页并点开快照回滚弹层
        final clientsTab = find.text('客户端');
        await tester.ensureVisible(clientsTab);
        await tester.tap(clientsTab);
        await tester.pumpAndSettle();
        await tester.tap(find.text('快照回滚'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.textContaining('配置快照历史与回滚'), findsOneWidget);
        await tester.tap(find.byIcon(Icons.close_rounded).last);
        await tester.pumpAndSettle();

        // 验证桌面端上游编辑器保留未编辑字段（icon / startupTimeoutSec / managed.*）
        tester.view.physicalSize = const Size(1280, 820);
        await tester.pumpAndSettle();
        final original = const MCPUpstreamTemplate(
          id: 'rag-svc',
          title: 'RAG',
          icon: 'sparkles',
          transport: kMCPTransportStreamableHTTP,
          url: 'http://127.0.0.1:19801/mcp',
          startupTimeoutSec: 45,
          managed: MCPManagedProcessConfig(
            enabled: true,
            runtime: kMCPManagedRuntimePython,
            command: 'python3',
            args: ['-m', 'rag'],
            env: {'KEEP_ME': '1'},
            startTimeoutSec: 25,
            stopGraceSec: 7,
            autoRestart: true,
            maxRestarts: 4,
          ),
        );
        MCPUpstreamTemplate? edited;
        final future = showMcpUpstreamEditorSheet(
          tester.element(find.byType(McpGatewayPage)),
          initial: original,
        ).then((v) => edited = v);
        await tester.pumpAndSettle();
        final saveBtn = find.text('保存服务');
        await tester.ensureVisible(saveBtn);
        await tester.tap(saveBtn);
        await tester.pumpAndSettle();
        await future;

        expect(edited, isNotNull);
        expect(edited!.icon, 'sparkles');
        expect(edited!.startupTimeoutSec, 45);
        expect(edited!.managed?.env['KEEP_ME'], '1');
        expect(edited!.managed?.startTimeoutSec, 25);
        expect(edited!.managed?.stopGraceSec, 7);
        expect(edited!.managed?.autoRestart, isTrue);
        expect(edited!.managed?.maxRestarts, 4);
        expect(container.read(mcpGatewayRepositoryProvider).initialized, isTrue);
      },
    );

    testWidgets(
      'Device-local upstreams with global/<id> runtimes deduplicate cleanly and pass exact service_id',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues(const {
          'base_url': 'http://127.0.0.1:18080',
          'api_key': 'test-key',
          'demo_mode': false,
        });
        final prefs = await SharedPreferences.getInstance();
        final fakeClient = _CapturingMcpRestClient();
        final localIds = ['sequential-thinking', 'fast-context', 'codegraph', 'context7', 'fastctx'];

        final seededState = McpGatewayState(
          initialized: true,
          config: const MCPConfigSnapshot(version: 3),
          overview: MCPMachinesOverviewResponse(
            configVersion: 3,
            machines: [
              MCPMachineOverviewItem(
                machineId: 'm-home',
                machineName: '笔记本#家',
                platform: 'windows',
                online: true,
                summary: const MCPMachineSummary(
                  enabled: true,
                  state: kMCPGatewayStateRunning,
                  listenAddr: '127.0.0.1:18790',
                  upstreamCount: 5,
                  runningUpstreams: 1,
                  sleepingUpstreams: 4,
                  exposedTools: 10,
                ),
              ),
            ],
          ),
          machineDetails: {
            'm-home': MCPMachineDetailResponse(
              machineId: 'm-home',
              machineName: '笔记本#家',
              platform: 'windows',
              online: true,
              configVersion: 3,
              summary: const MCPMachineSummary(
                enabled: true,
                state: kMCPGatewayStateRunning,
                listenAddr: '127.0.0.1:18790',
                upstreamCount: 5,
                runningUpstreams: 1,
                sleepingUpstreams: 4,
                exposedTools: 10,
              ),
              override: MCPDeviceOverride(
                machineId: 'm-home',
                localUpstreams: [
                  for (final id in localIds)
                    MCPUpstreamTemplate(
                      id: id,
                      scope: '',
                      transport: kMCPTransportStdio,
                      command: 'npx',
                      enabled: true,
                    ),
                ],
              ),
              upstreams: [
                for (final id in localIds)
                  MCPUpstreamRuntime(
                    serviceId: 'global/$id',
                    scope: kMCPScopeGlobal,
                    upstreamId: id,
                    transport: kMCPTransportStdio,
                    enabled: true,
                    localOnly: true,
                    status: id == 'fastctx'
                        ? kMCPLifecycleRunning
                        : kMCPLifecycleSleeping,
                    exposedTools: 2,
                    totalTools: 2,
                  ),
              ],
            ),
          },
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              mcpSelectedMachineIdProvider.overrideWith((ref) => 'm-home'),
              mcpGatewayTabProvider.overrideWith((ref) => 0),
              mcpGatewayRepositoryProvider.overrideWith(
                (ref) => _TestMcpGatewayRepository(
                  ref,
                  fakeClient,
                  initialState: seededState,
                ),
              ),
            ],
            child: MaterialApp(
              theme: QingyaTheme.dark(),
              home: const McpGatewayPage(initialMachineId: 'm-home'),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 绝不重复：页签与卡片标题均为 5，且每个服务只渲染一次、每行都有 Switch
        expect(find.text('服务 (5)'), findsOneWidget);
        expect(find.text('工具服务（5）'), findsOneWidget);
        expect(find.text('fastctx'), findsOneWidget);
        expect(find.text('codegraph'), findsOneWidget);
        expect(find.byType(Switch), findsNWidgets(5));

        // 点击 fastctx 的休眠按钮，必须向监测端下发规范 service_id = "global/fastctx"
        await tester.tap(find.byTooltip('暂停休眠').first);
        await tester.pumpAndSettle();
        final sleepCmd = fakeClient.commands.firstWhere(
          (c) => c.type == 'mcp_sleep_service',
        );
        final mcpPayload = sleepCmd.payload['mcp'] as Map<String, dynamic>;
        expect(mcpPayload['service_id'], 'global/fastctx');
      },
    );
  });
}

class _CapturingMcpRestClient extends RestClient {
  _CapturingMcpRestClient() : super(baseUrl: 'http://127.0.0.1:18080', apiKey: 'test-key');

  final List<({String machineId, String type, Map<String, dynamic> payload})>
      commands = [];
  bool failNext = false;

  @override
  Future<MachineCommand> runMonitorCommand({
    required String machineId,
    required String type,
    Map<String, dynamic> payload = const {},
    Duration timeout = const Duration(seconds: 90),
  }) async {
    commands.add((machineId: machineId, type: type, payload: payload));
    if (failNext) {
      failNext = false;
      throw RestException(500, 'simulated failure');
    }
    if (type == 'mcp_restore_snapshot') {
      return MachineCommand(
        id: 'cmd-1',
        machineId: machineId,
        app: 'monitor',
        type: type,
        status: 'succeeded',
        resultJson: '{"ok": true, "restored_id": "snap-42", "client": "codex", "target_path": "~/.codex/config.toml"}',
      );
    }
    if (type == 'mcp_list_snapshots') {
      return MachineCommand(
        id: 'cmd-2',
        machineId: machineId,
        app: 'monitor',
        type: type,
        status: 'succeeded',
        resultJson: '{"items": []}',
      );
    }
    return MachineCommand(
      id: 'cmd-3',
      machineId: machineId,
      app: 'monitor',
      type: type,
      status: 'succeeded',
      resultJson: '{"ok": true}',
    );
  }
}

class _TestMcpGatewayRepository extends McpGatewayRepository {
  _TestMcpGatewayRepository(
    super.ref,
    this._fakeClient, {
    McpGatewayState? initialState,
  }) {
    if (initialState != null) {
      state = initialState;
    }
  }

  final RestClient _fakeClient;

  @override
  RestClient createRestClient(String baseUrl, String apiKey) => _fakeClient;
}
