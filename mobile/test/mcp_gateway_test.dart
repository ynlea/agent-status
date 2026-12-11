import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:qingya/app.dart';
import 'package:qingya/data/api/mcp_live_ws_client.dart';
import 'package:qingya/data/api/rest_client.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/mcp_repository.dart';
import 'package:qingya/domain/mcp_models.dart';
import 'package:qingya/domain/mcp_snippet_parser.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/pages/agents_page.dart';
import 'package:qingya/ui/pages/mcp_gateway_page.dart';
import 'package:qingya/ui/pages/projects_page.dart';
import 'package:qingya/ui/pages/session_detail_page.dart';
import 'package:qingya/ui/pages/usage_page.dart';
import 'package:qingya/ui/widgets/charts/movers_comparison_card.dart';
import 'package:qingya/ui/widgets/common/header_device_menu.dart';
import 'package:qingya/ui/widgets/mcp/mcp_common_widgets.dart';
import 'package:qingya/ui/widgets/mcp/mcp_editors.dart';
import 'package:qingya/ui/widgets/mcp/mcp_linkage_cards.dart';
import 'package:qingya/ui/widgets/mcp/mcp_live_routing_panel.dart';
import 'package:qingya/ui/widgets/mcp/mcp_settings_sheet.dart';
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
      'Desktop grouped sidebar exposes all 5 gateway views, live routing topology, replay, and full management flow',
      (tester) async {
        await pumpApp(tester, size: const Size(1280, 820));

        // 桌面侧栏应展示重组后的「工作区（Agent代理 / MCP管理 / SKILL管理 / SKILL市场 / 项目覆写）」与「MCP 网关（实时路由 / 调用日志）」
        expect(find.text('监控'), findsOneWidget);
        expect(find.text('分析'), findsOneWidget);
        expect(find.text('工作区'), findsOneWidget);
        expect(find.text('Agent代理'), findsOneWidget);
        expect(find.text('MCP管理'), findsOneWidget);
        expect(find.text('SKILL管理'), findsOneWidget);
        expect(find.text('SKILL市场'), findsOneWidget);
        expect(find.text('项目覆写'), findsOneWidget);
        expect(find.text('MCP 网关'), findsOneWidget);
        expect(find.text('实时路由'), findsOneWidget);
        expect(find.text('调用日志'), findsOneWidget);
        expect(find.text('技能管理'), findsNothing);
        expect(find.text('客户端'), findsNothing);

        Future<void> pumpLiveRoutingFrames([
          Duration step = const Duration(milliseconds: 420),
        ]) async {
          await tester.pump();
          await tester.pump(step);
          await tester.pump(const Duration(milliseconds: 60));
        }

        // 点击侧栏「实时路由」进入网关实时路由页（桌面端顶栏不重复渲染内联 Tab 条）
        await tester.tap(find.text('实时路由'));
        await pumpLiveRoutingFrames();
        expect(tester.takeException(), isNull);
        expect(find.byType(McpGatewayPage), findsOneWidget);

        // 实时路由拓扑：单设备全幅锁屏舞台，展示已接入代理、端点地址、上游服务、项目分组与回放按钮
        expect(find.text('2 已连接'), findsWidgets);
        expect(find.text('http://127.0.0.1:18790/mcp'), findsWidgets);
        expect(find.text('回放最近调用'), findsWidgets);
        expect(find.text('Claude'), findsWidgets);
        expect(find.text('Codex'), findsWidgets);
        expect(find.text('Context7 文档库'), findsWidgets);
        expect(find.text('Linux 工作区文件'), findsWidgets);
        expect(find.text('Qingya 轻芽'), findsWidgets);
        expect(find.text('1 服务'), findsWidgets);
        expect(find.text('立即更新对话'), findsWidgets);
        expect(find.text('手机端为快捷控台'), findsNothing);
        expect(find.text('最近轨迹'), findsNothing);

        // 触发「回放最近调用」脉冲动画并平稳走完 1.22s 单次流光周期
        await tester.tap(find.text('回放最近调用').first);
        for (var f = 0; f < 30; f++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(tester.takeException(), isNull);

        // 展开右侧项目分组卡片，查看其内部成员服务
        await tester.tap(find.text('1 服务').first);
        await pumpLiveRoutingFrames();
        expect(find.text('本地 SQLite 调试'), findsWidgets);

        // 点选拓扑中的「Context7 文档库」卡片直接打开服务详情抽屉
        await tester.tap(find.text('Context7 文档库').first);
        await pumpLiveRoutingFrames();
        expect(find.text('测试连接'), findsOneWidget);
        expect(find.text('本机覆写'), findsOneWidget);
        expect(find.text('context7__find_lib'), findsOneWidget);
        await tester.tap(find.text('context7__find_lib'));
        await pumpLiveRoutingFrames();
        expect(find.text('暴露工具名与长度预算'), findsOneWidget);
        expect(find.text('单工具试跑'), findsOneWidget);
        await tester.tap(find.byIcon(Icons.close_rounded).last);
        await pumpLiveRoutingFrames();
        await tester.tap(find.byIcon(Icons.close_rounded).last);
        await pumpLiveRoutingFrames();

        // 点击底部「查看日志」直达调用日志视图（离开实时路由后动效立即停止）
        final viewLogsBtn = find.text('查看日志').first;
        await tester.ensureVisible(viewLogsBtn);
        await pumpLiveRoutingFrames(const Duration(milliseconds: 120));
        await tester.tap(viewLogsBtn);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final callRowFromLive = find.text('context7__find_lib').last;
        await tester.ensureVisible(callRowFromLive);
        await tester.pumpAndSettle();
        await tester.tap(callRowFromLive);
        await tester.pumpAndSettle();
        expect(find.text('已脱敏'), findsOneWidget);
        expect(find.text('重新执行'), findsOneWidget);
        await tester.tap(find.byIcon(Icons.close_rounded).last);
        await tester.pumpAndSettle();

        // 通过桌面侧栏切换到「MCP管理」
        await tester.tap(find.text('MCP管理'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('一键导入'), findsOneWidget);
        expect(find.text('添加服务'), findsOneWidget);
        expect(find.text('全部休眠'), findsOneWidget);
        expect(find.text('立即更新对话'), findsOneWidget);

        // 点击待更新对话提示立即生效
        await tester.tap(find.text('立即更新对话'));
        await tester.pumpAndSettle();
        expect(find.text('立即更新对话'), findsNothing);

        // 点击「一键导入」在多设备视图先选目标设备，再弹出多渠道聚合导入向导，导入后服务原地立刻出现
        await tester.tap(find.text('一键导入'));
        await tester.pumpAndSettle();
        if (find.text('一键导入旧配置').evaluate().isNotEmpty) {
          await tester.tap(find.text('ThinkPad-X1').last);
          await tester.pumpAndSettle();
        }
        expect(find.text('一键导入本机配置'), findsOneWidget);
        expect(find.text('Linear 议题'), findsOneWidget);
        expect(find.text('本地 SQLite 查询'), findsOneWidget);
        await tester.tap(find.text('确认导入 (3)'));
        await tester.pumpAndSettle();
        expect(find.text('Linear 议题'), findsOneWidget);
        expect(find.text('本地 SQLite 查询'), findsOneWidget);

        // 打开「添加服务」弹窗：验证简洁表单、类 CC-Switch 的 JSON / 粘贴双向识别与折叠高级选项
        await tester.tap(find.text('添加服务'));
        await tester.pumpAndSettle();
        expect(find.text('端点地址'), findsOneWidget);
        expect(find.text('高级选项'), findsOneWidget);
        await tester.tap(find.text('JSON / 粘贴'));
        await tester.pumpAndSettle();
        final jsonField = find.byWidgetPredicate(
          (w) =>
              w is TextField &&
              (w.decoration?.hintText?.contains('mcpServers') ?? false),
        );
        await tester.enterText(
          jsonField,
          '{"mcpServers":{"fetch-hub":{"url":"https://fetch.example.com/mcp"}}}',
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('已识别 (JSON)'), findsOneWidget);
        await tester.tap(find.text('填入表单'));
        await tester.pumpAndSettle();
        expect(find.textContaining('已从 JSON 自动填入'), findsOneWidget);
        await tester.tap(find.text('保存服务'));
        await tester.pumpAndSettle();
        expect(find.text('fetch-hub'), findsOneWidget);

        // 服务页支持按关键词搜索筛选
        await tester.enterText(
          find.byType(TextField).first,
          'fetch-hub',
        );
        await tester.pumpAndSettle();
        expect(find.text('MCP服务（1）'), findsOneWidget);
        await tester.tap(find.text('重置'));
        await tester.pumpAndSettle();

        // 点击右上角「网关设置」直接进入全站设置页的「MCP 网关」二级分组（含设备、全局策略、密钥与令牌）
        await tester.tap(find.byTooltip('网关设置'));
        await tester.pumpAndSettle();
        expect(find.text('设备网关'), findsOneWidget);
        expect(find.text('全局默认策略'), findsOneWidget);
        expect(find.text('新增密钥'), findsOneWidget);
        expect(find.textContaining('sk-···9f2a'), findsOneWidget);
        expect(find.text('新建令牌'), findsOneWidget);
        // 令牌脱敏后缀不再重复拼接两组省略点
        expect(find.textContaining('······'), findsNothing);
        // 点返回回到全站设置二级主页，确认统一收纳结构
        await tester.tap(find.byTooltip('返回'));
        await tester.pumpAndSettle();
        expect(find.text('连接与服务'), findsOneWidget);
        expect(find.text('通知提醒'), findsOneWidget);
        expect(find.text('外观与显示'), findsOneWidget);
        expect(find.text('关于与更新'), findsOneWidget);

        // 通过桌面侧栏切换到共用「Agent代理」页：展示等高极简卡片、独立双开关与统一历史快照
        await tester.tap(find.text('Agent代理'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(AgentsPage), findsOneWidget);
        expect(find.text('添加代理'), findsWidgets);
        expect(find.text('历史快照'), findsWidgets);
        expect(find.text('在线连接'), findsWidgets);
        expect(find.text('Claude Code'), findsWidgets);

        // 通过桌面侧栏切换到共用「项目覆写」页：桌面端主从双栏 + 三页签常驻展示右侧项目详情区
        await tester.tap(find.text('项目覆写'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(ProjectsPage), findsOneWidget);
        expect(find.byType(QingyaHeaderDeviceMenu), findsOneWidget);
        expect(find.text('新建项目'), findsOneWidget);
        expect(find.text('Qingya 轻芽'), findsWidgets);
        await tester.tap(find.text('Qingya 轻芽').first);
        await tester.pumpAndSettle();
        expect(find.text('基础信息'), findsOneWidget);
        expect(find.text('修改目录'), findsWidgets);
        await tester.tap(
          find.descendant(
            of: find.byType(ProjectsPage),
            matching: find.textContaining('MCP管理'),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('本地 SQLite 调试'), findsOneWidget);
        expect(find.text('添加专属服务'), findsWidgets);
        await tester.tap(
          find.descendant(
            of: find.byType(ProjectsPage),
            matching: find.textContaining('SKILL管理'),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('项目级技能'), findsWidgets);
        expect(find.text('添加技能'), findsWidgets);
        await tester.tap(
          find.descendant(
            of: find.byType(ProjectsPage),
            matching: find.text('基础信息'),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('删除项目'));
        await tester.pumpAndSettle();
        expect(find.text('确认删除'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        // 通过桌面侧栏切换到「调用日志」：按当前设备过滤并展示具体时间，验证筛选弹层、重置与清空二次确认
        await tester.tap(find.text('调用日志').first);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(McpHeaderDeviceMenu), findsOneWidget);
        expect(find.text('共 3 条记录'), findsOneWidget);
        expect(find.textContaining('分钟前'), findsNothing);
        await tester.tap(find.byTooltip('筛选'));
        await tester.pumpAndSettle();
        expect(find.text('筛选调用日志'), findsOneWidget);
        await tester.tap(find.text('已拦截').last);
        await tester.pumpAndSettle();
        await tester.tap(find.text('应用'));
        await tester.pumpAndSettle();
        expect(find.text('共 1 条记录'), findsOneWidget);
        await tester.tap(find.text('重置'));
        await tester.pumpAndSettle();
        expect(find.text('共 3 条记录'), findsOneWidget);
        await tester.tap(find.byTooltip('清空日志'));
        await tester.pumpAndSettle();
        expect(find.text('确认清空'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'Mobile enforces capability boundary while keeping live routing, view/toggle/sleep/detail/replay working',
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

        // 进入手机端网关页（默认展示实时路由）
        await tester.tap(find.text('MCP 网关 ›'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(McpGatewayPage), findsOneWidget);
        expect(find.text('实时路由'), findsWidgets);
        expect(find.text('回放最近调用'), findsWidgets);
        expect(find.text('手机端为快捷控台'), findsOneWidget);
        expect(find.text('一键导入'), findsNothing);
        expect(find.text('添加服务'), findsNothing);

        // 切换到 Tab 1（MCP管理）：手机端保留全部休眠与服务开关，且分段条不再混入虚假的「Agent代理 / 项目覆写」跳转项
        await tester.tap(find.textContaining('MCP管理 ('));
        await tester.pumpAndSettle();
        expect(find.text('全部休眠'), findsOneWidget);
        expect(find.byType(Switch), findsWidgets);
        expect(find.text('Agent代理'), findsNothing);

        // Tab 4（调用日志）：支持查看脱敏明细并触发重放
        await tester.tap(find.text('调用日志'));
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
        Navigator.of(tester.element(find.text('重新执行'))).pop();
        await tester.pumpAndSettle();

        // 返回设备页：通过设备页顶部的「Agent代理 ›」「项目覆写 ›」直达入口进入工作区，验证手机只读边界
        await tester.tap(find.byTooltip('返回'));
        await tester.pumpAndSettle();
        expect(find.text('Agent代理 ›'), findsOneWidget);
        expect(find.text('项目覆写 ›'), findsOneWidget);

        await tester.tap(find.text('Agent代理 ›'));
        await tester.pumpAndSettle();
        expect(find.byType(AgentsPage), findsOneWidget);
        expect(find.text('代理开关与配置请在桌面端操作'), findsOneWidget);
        expect(find.text('添加代理'), findsNothing);
        expect(find.text('历史快照'), findsWidgets);
        await tester.tap(find.byTooltip('返回'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('项目覆写 ›'));
        await tester.pumpAndSettle();
        expect(find.byType(ProjectsPage), findsOneWidget);
        expect(find.text('项目配置请在桌面端操作'), findsOneWidget);
        expect(find.text('新建项目'), findsNothing);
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
      'UsagePage ultraWide bottom analytics row aligns MoversComparisonCard and UsageMcpSummaryCard height',
      (tester) async {
        tester.view.physicalSize = const Size(1920, 1080);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues(const {'demo_mode': true});
        final prefs = await SharedPreferences.getInstance();

        for (final theme in [QingyaTheme.dark(), QingyaTheme.light()]) {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
              child: MaterialApp(
                theme: theme,
                home: const UsagePage(),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);

          await tester.scrollUntilVisible(
            find.text('网关工具调用分布'),
            400,
            scrollable: find.byType(Scrollable).first,
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);

          final moversFinder = find.byType(MoversComparisonCard);
          final mcpFinder = find.byType(UsageMcpSummaryCard);
          expect(moversFinder, findsOneWidget);
          expect(mcpFinder, findsOneWidget);

          final moversRect = tester.getRect(moversFinder);
          final mcpRect = tester.getRect(mcpFinder);
          expect(mcpRect.top, closeTo(moversRect.top, 0.5));
          expect(mcpRect.bottom, closeTo(moversRect.bottom, 0.5));
          expect(mcpRect.height, closeTo(moversRect.height, 0.5));
        }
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
              mcpGatewayTabProvider.overrideWith((ref) => kMcpTabRouting),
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
              mcpGatewayTabProvider.overrideWith((ref) => kMcpTabRouting),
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
        expect(find.text('回放最近调用'), findsWidgets);

        // 切到 MCP管理 Tab，验证活跃对话折叠条展开后在 360px 下不溢出
        await tester.tap(find.textContaining('MCP管理 ('));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final sessionsToggle = find.textContaining('活跃对话正连接此网关');
        await tester.ensureVisible(sessionsToggle);
        await tester.pumpAndSettle();
        await tester.tap(sessionsToggle);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 360px 窄屏验证共用「代理」页与配置快照弹层不溢出
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              mcpGatewayTabProvider.overrideWith((ref) => kMcpTabRouting),
              mcpSelectedMachineIdProvider.overrideWith((ref) => 'm-thinkbook'),
            ],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const AgentsPage(initialMachineId: 'm-thinkbook'),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('历史快照').first);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('网关配置'), findsOneWidget);
        expect(find.text('技能目录'), findsOneWidget);
        await tester.tap(find.text('技能目录'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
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
          tester.element(find.byType(AgentsPage)),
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
        final container = ProviderScope.containerOf(
          tester.element(find.byType(AgentsPage)),
        );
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
              mcpGatewayTabProvider.overrideWith((ref) => kMcpTabServices),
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
        expect(find.text('MCP管理 (5)'), findsOneWidget);
        expect(find.text('MCP服务（5）'), findsOneWidget);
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

    testWidgets(
      'Live routing WS connects ONLY while on routing page, shows real-time in-flight tool, and disconnects on leave',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues(const {
          'demo_mode': false,
          'base_url': 'http://127.0.0.1:8080',
          'api_key': 'secret-key',
        });
        final prefs = await SharedPreferences.getInstance();

        final createdClients = <_FakeMcpLiveWsClient>[];
        final fakeRest = _CapturingMcpRestClient();
        const machine = MCPMachineOverviewItem(
          machineId: 'm-live',
          machineName: 'Workstation',
          platform: 'linux',
          online: true,
          summary: MCPMachineSummary(
            enabled: true,
            state: kMCPGatewayStateRunning,
            listenAddr: '127.0.0.1:18790',
            activeSessions: 1,
            upstreamCount: 1,
            runningUpstreams: 1,
          ),
        );
        final seeded = McpGatewayState(
          initialized: true,
          config: const MCPConfigSnapshot(
            version: 1,
            upstreams: [
              MCPUpstreamTemplate(
                id: 'context7',
                scope: kMCPScopeGlobal,
                title: 'Context7 文档库',
                transport: kMCPTransportStreamableHTTP,
                url: 'https://context7.example/mcp',
                enabled: true,
              ),
            ],
          ),
          overview: const MCPMachinesOverviewResponse(
            configVersion: 1,
            machines: [machine],
          ),
          machineDetails: {
            'm-live': MCPMachineDetailResponse(
              machineId: 'm-live',
              machineName: 'Workstation',
              online: true,
              summary: machine.summary,
              override: const MCPDeviceOverride(machineId: 'm-live'),
              activeSessions: const [
                MCPActiveSession(
                  sessionId: 'sess-live-1',
                  clientName: 'Claude Code',
                  clientKind: 'claude-code',
                  toolCount: 8,
                ),
              ],
              upstreams: const [
                MCPUpstreamRuntime(
                  serviceId: 'global/context7',
                  scope: kMCPScopeGlobal,
                  upstreamId: 'context7',
                  title: 'Context7 文档库',
                  transport: kMCPTransportStreamableHTTP,
                  enabled: true,
                  status: kMCPLifecycleRunning,
                  health: kMCPUpstreamHealthRunning,
                  exposedTools: 2,
                  totalTools: 2,
                ),
              ],
            ),
          },
        );

        Widget buildHost({required bool liveActive}) {
          return ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              mcpGatewayRepositoryProvider.overrideWith(
                (ref) => _TestMcpGatewayRepository(
                  ref,
                  fakeRest,
                  initialState: seeded,
                ),
              ),
              mcpLiveWsClientFactoryProvider.overrideWithValue(({
                required String baseUrl,
                required String apiKey,
                required String machineId,
              }) {
                final c = _FakeMcpLiveWsClient(
                  baseUrl: baseUrl,
                  apiKey: apiKey,
                  machineId: machineId,
                );
                createdClients.add(c);
                return c;
              }),
            ],
            child: MaterialApp(
              theme: QingyaTheme.dark(),
              home: Scaffold(
                body: SingleChildScrollView(
                  child: McpLiveRoutingTab(
                    state: seeded,
                    liveActive: liveActive,
                    onJumpToServices: () {},
                    onJumpToClients: () {},
                    onJumpToCalls: () {},
                  ),
                ),
              ),
            ),
          );
        }

        // 1. 页面未激活时（如在其它侧栏分支）绝对不建立实时连接
        await tester.pumpWidget(buildHost(liveActive: false));
        await tester.pumpAndSettle();
        expect(createdClients, isEmpty);

        // 2. 切入实时路由页后立即建连并显示实时通道与实时执行中的工具走向
        await tester.pumpWidget(buildHost(liveActive: true));
        await tester.pumpAndSettle();
        expect(createdClients.length, 1);
        final client1 = createdClients.first;
        expect(client1.connectCalls, 1);
        expect(client1.disposeCalls, 0);
        expect(client1.machineId, 'm-live');

        client1.onConnectionChanged?.call(true);
        await tester.pump();
        expect(find.text('实时'), findsOneWidget);

        // 推送「开始执行」事件：画布立刻显示执行中的具体工具名与执行中状态
        client1.onCallEvent?.call(
          MCPLiveCallEvent(
            callId: 'call-rt-1',
            machineId: 'm-live',
            sessionId: 'sess-live-1',
            clientName: 'Claude Code',
            clientKind: 'claude-code',
            upstreamId: 'context7',
            serviceId: 'global/context7',
            toolName: 'context7__query_docs',
            phase: kMCPLiveCallPhaseStarted,
            startedAt: DateTime.now(),
            at: DateTime.now(),
          ),
        );
        await tester.pump();
        expect(find.text('query_docs'), findsWidgets);
        expect(find.text('执行中'), findsWidgets);

        // 推送「执行完成」事件：清除执行中状态并立即展示耗时
        client1.onCallEvent?.call(
          MCPLiveCallEvent(
            callId: 'call-rt-1',
            machineId: 'm-live',
            sessionId: 'sess-live-1',
            clientName: 'Claude Code',
            clientKind: 'claude-code',
            upstreamId: 'context7',
            serviceId: 'global/context7',
            toolName: 'context7__query_docs',
            phase: kMCPLiveCallPhaseFinished,
            status: kMCPCallStatusOK,
            durationMs: 92,
            startedAt: DateTime.now(),
            at: DateTime.now(),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('执行中'), findsNothing);
        expect(find.textContaining('92ms'), findsWidgets);

        // 3. 离开实时路由页后立刻断开释放连接
        await tester.pumpWidget(buildHost(liveActive: false));
        await tester.pumpAndSettle();
        expect(client1.disposeCalls, 1);
        expect(find.text('实时'), findsNothing);
      },
    );

    test(
      'parseMcpServiceSnippets recognizes JSONC, bare fragments, Codex TOML, CLI commands, and URLs',
      () {
        // 1. Markdown 代码块 + JSONC 注释 + 尾随逗号 + 多服务
        final jsonc = parseMcpServiceSnippets('''
```json
{
  // comment with https://example.com inside
  "mcpServers": {
    "context7": {
      "url": "https://mcp.context7.com/mcp",
      "headers": { "Authorization": "Bearer \${secret:C7}", },
    },
    "github": {
      "command": "npx",
      "args": ["-y", "@modelcontextprotocol/server-github"],
      "env": { "GITHUB_TOKEN": "ghp_demo", },
    },
  },
}
```
''');
        expect(jsonc.ok, isTrue);
        expect(jsonc.items.length, 2);
        expect(jsonc.items[0].id, 'context7');
        expect(jsonc.items[0].transport, kMCPTransportStreamableHTTP);
        expect(jsonc.items[0].headers['Authorization'], 'Bearer \${secret:C7}');
        expect(jsonc.items[1].id, 'github');
        expect(jsonc.items[1].transport, kMCPTransportStdio);
        expect(jsonc.items[1].command, 'npx');
        expect(jsonc.items[1].args, ['-y', '@modelcontextprotocol/server-github']);
        expect(jsonc.items[1].env['GITHUB_TOKEN'], 'ghp_demo');

        // 2. 无外层花括号的 JSON 片段（从 mcpServers 里直接复制一行）
        final frag = parseMcpServiceSnippets(
          '"linear": { "url": "https://mcp.linear.app/sse" },',
        );
        expect(frag.ok, isTrue);
        expect(frag.items.single.id, 'linear');
        expect(frag.items.single.transport, kMCPTransportSSE);

        // 3. Codex TOML 片段
        final toml = parseMcpServiceSnippets('''
[mcp_servers.fs_local]
command = "npx"
args = ["-y", "@modelcontextprotocol/server-filesystem", "/workspace"]

[mcp_servers.fs_local.env]
NODE_ENV = "production"
''');
        expect(toml.ok, isTrue);
        expect(toml.items.single.sourceFormat, 'TOML');
        expect(toml.items.single.id, 'fs_local');
        expect(toml.items.single.command, 'npx');
        expect(toml.items.single.args.last, '/workspace');
        expect(toml.items.single.env['NODE_ENV'], 'production');

        // 4. claude mcp add 命令
        final claudeCmd = parseMcpServiceSnippets(
          'claude mcp add --transport http context7 https://mcp.context7.com/mcp --header "Authorization: Bearer tok123"',
        );
        expect(claudeCmd.ok, isTrue);
        expect(claudeCmd.items.single.sourceFormat, 'CLI');
        expect(claudeCmd.items.single.id, 'context7');
        expect(claudeCmd.items.single.url, 'https://mcp.context7.com/mcp');
        expect(claudeCmd.items.single.headers['Authorization'], 'Bearer tok123');

        // 5. 裸 npx / uvx 启动命令
        final npxCmd = parseMcpServiceSnippets(
          r'$ npx -y @upstash/context7-mcp',
        );
        expect(npxCmd.ok, isTrue);
        expect(npxCmd.items.single.transport, kMCPTransportStdio);
        expect(npxCmd.items.single.command, 'npx');
        expect(npxCmd.items.single.id, 'context7-mcp');

        // 6. 裸远程 URL（自动识别 SSE）
        final urlOnly = parseMcpServiceSnippets('https://mcp.demo.dev/sse');
        expect(urlOnly.ok, isTrue);
        expect(urlOnly.items.single.sourceFormat, 'URL');
        expect(urlOnly.items.single.transport, kMCPTransportSSE);
        expect(urlOnly.items.single.id, 'demo');
      },
    );

    testWidgets(
      '实时路由按设备分视角展示、顶栏右侧切换设备、按代理维度聚合多条同名连接并保留单条具体时间摘要',
      (tester) async {
        tester.view.physicalSize = const Size(1440, 960);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        SharedPreferences.setMockInitialValues(const {
          'demo_mode': false,
          'base_url': 'http://127.0.0.1:8080',
          'api_key': 'secret-key',
        });
        final prefs = await SharedPreferences.getInstance();
        final fakeRest = _CapturingMcpRestClient();
        final createdClients = <_FakeMcpLiveWsClient>[];
        final now = DateTime.now();
        final machineA = MCPMachineOverviewItem(
          machineId: 'm-link',
          machineName: '笔记本#家',
          platform: 'linux',
          online: true,
          summary: const MCPMachineSummary(
            enabled: true,
            state: kMCPGatewayStateRunning,
            listenAddr: '127.0.0.1:18790',
            activeSessions: 2,
            upstreamCount: 1,
            exposedTools: 2,
          ),
        );
        final machineB = MCPMachineOverviewItem(
          machineId: 'm-office',
          machineName: '公司台式机',
          platform: 'windows',
          online: true,
          summary: const MCPMachineSummary(
            enabled: true,
            state: kMCPGatewayStateRunning,
            listenAddr: '127.0.0.1:18791',
            activeSessions: 1,
            upstreamCount: 1,
            exposedTools: 2,
          ),
        );
        final detailA = MCPMachineDetailResponse(
          machineId: 'm-link',
          machineName: '笔记本#家',
          platform: 'linux',
          online: true,
          configVersion: 3,
          summary: machineA.summary,
          override: const MCPDeviceOverride(machineId: 'm-link'),
          upstreams: const [
            MCPUpstreamRuntime(
              serviceId: 'global/fast-context',
              upstreamId: 'fast-context',
              scope: kMCPScopeGlobal,
              transport: kMCPTransportStdio,
              enabled: true,
              status: kMCPLifecycleSleeping,
              exposedTools: 2,
            ),
          ],
          activeSessions: [
            MCPActiveSession(
              sessionId: 'agy-conn-1',
              clientName: 'antigravity-client',
              clientKind: 'antigravity',
              tokenSuffix: '···1111',
              toolCount: 2,
              pendingSync: true,
              connectedAt: now.subtract(const Duration(minutes: 10)),
              lastActiveAt: now.subtract(const Duration(seconds: 20)),
              agentSessionId: 'conv-agy-1',
              agentSessionName: '网关架构重构',
              agentSessionState: 'working',
              agentSlug: 'antigravity',
              agentSessionCwd: '/home/demo/agent-status',
              linkConfidence: kMCPLinkConfidenceExact,
            ),
            MCPActiveSession(
              sessionId: 'agy-conn-2',
              clientName: 'antigravity-client',
              clientKind: 'antigravity',
              tokenSuffix: '···2222',
              toolCount: 2,
              connectedAt: now.subtract(const Duration(minutes: 8)),
              lastActiveAt: now.subtract(const Duration(minutes: 5)),
            ),
          ],
        );
        final detailB = MCPMachineDetailResponse(
          machineId: 'm-office',
          machineName: '公司台式机',
          platform: 'windows',
          online: true,
          configVersion: 3,
          summary: machineB.summary,
          override: const MCPDeviceOverride(machineId: 'm-office'),
          upstreams: const [
            MCPUpstreamRuntime(
              serviceId: 'global/context7',
              upstreamId: 'context7',
              scope: kMCPScopeGlobal,
              transport: kMCPTransportStdio,
              enabled: true,
              status: kMCPLifecycleRunning,
              exposedTools: 2,
            ),
          ],
          activeSessions: [
            MCPActiveSession(
              sessionId: 'pi-conn-1',
              clientName: 'pi-mcp-qingya',
              clientKind: 'pi',
              tokenSuffix: '···3333',
              toolCount: 2,
              connectedAt: now.subtract(const Duration(minutes: 4)),
              lastActiveAt: now.subtract(const Duration(seconds: 10)),
            ),
          ],
        );
        final call1 = MCPCallSummary(
          callId: 'call-agy-1',
          machineId: 'm-link',
          machineName: '笔记本#家',
          sessionId: 'agy-conn-1',
          agentSessionId: 'conv-agy-1',
          clientName: 'antigravity-client',
          clientKind: 'antigravity',
          upstreamId: 'fast-context',
          serviceId: 'global/fast-context',
          toolName: 'fast-context__fast_context_search',
          status: kMCPCallStatusOK,
          durationMs: 6140,
          occurredAt: now.subtract(const Duration(seconds: 30)),
        );
        final call2 = MCPCallSummary(
          callId: 'call-agy-2',
          machineId: 'm-link',
          machineName: '笔记本#家',
          sessionId: 'agy-conn-2',
          clientName: 'antigravity-client',
          clientKind: 'antigravity',
          upstreamId: 'fast-context',
          serviceId: 'global/fast-context',
          toolName: 'fast-context__extract_windsurf_key',
          status: kMCPCallStatusOK,
          durationMs: 120,
          occurredAt: now.subtract(const Duration(minutes: 2)),
        );
        final initialState = McpGatewayState(
          initialized: true,
          overview: MCPMachinesOverviewResponse(machines: [machineA, machineB]),
          machineDetails: {'m-link': detailA, 'm-office': detailB},
          callsPage: MCPCallsListResponse(
            items: [call1, call2],
            total: 2,
          ),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              mcpSelectedMachineIdProvider.overrideWith((ref) => 'm-link'),
              mcpGatewayTabProvider.overrideWith((ref) => kMcpTabRouting),
              mcpLiveWsClientFactoryProvider.overrideWithValue(({
                required String baseUrl,
                required String apiKey,
                required String machineId,
              }) {
                final c = _FakeMcpLiveWsClient(
                  baseUrl: baseUrl,
                  apiKey: apiKey,
                  machineId: machineId,
                );
                createdClients.add(c);
                return c;
              }),
              mcpGatewayRepositoryProvider.overrideWith(
                (ref) => _TestMcpGatewayRepository(
                  ref,
                  fakeRest,
                  initialState: initialState,
                ),
              ),
              sessionMcpLinkageProvider.overrideWith(
                (ref, key) async => SessionMcpLinkageData(
                  analytics: const MCPAnalyticsResponse(groupBy: 'tool'),
                  calls: MCPCallsListResponse(
                    items: key.sessionId == 'agy-conn-1'
                        ? [call1]
                        : const [],
                    total: key.sessionId == 'agy-conn-1' ? 1 : 0,
                  ),
                ),
              ),
            ],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const McpGatewayPage(
                initialMachineId: 'm-link',
                initialTab: kMcpTabRouting,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1. 按设备分视角：仅连接并展示当前设备「笔记本#家」，顶栏右侧提供设备切换器
        expect(createdClients.length, 1);
        expect(createdClients.single.machineId, 'm-link');
        expect(find.byType(McpHeaderDeviceMenu), findsOneWidget);
        expect(find.byKey(const ValueKey('routing_card_m-link')), findsOneWidget);
        expect(find.byKey(const ValueKey('routing_card_m-office')), findsNothing);

        // 2. 笔记本#家下的两条 antigravity-client 合并为 1 张代理卡片（显示 2 连接），不再展示脆弱会话名
        expect(find.text('2 连接'), findsOneWidget);
        expect(find.text('网关架构重构'), findsNothing);
        // 保留单条最新调用摘要（展示具体时间），去掉「最近轨迹」多胶囊条
        expect(find.text('最近轨迹'), findsNothing);
        expect(find.textContaining('fast-context__fast_context_search'), findsOneWidget);
        expect(find.textContaining('分钟前'), findsNothing);

        // 3. 点击笔记本#家（Antigravity 2 连接）的详情入口 -> 展开 2 条活跃连接 -> 点击首条打开网关会话详情抽屉
        final agyDetailBtn = find.descendant(
          of: find.byKey(const ValueKey('routing_card_m-link')),
          matching: find.byTooltip('查看代理连接详情（也可双击卡片）'),
        );
        await tester.ensureVisible(agyDetailBtn);
        await tester.pumpAndSettle();
        await tester.tap(agyDetailBtn);
        await tester.pumpAndSettle();
        expect(find.textContaining('当前聚合 2 条活跃连接'), findsOneWidget);

        await tester.tap(find.textContaining('···1111'));
        await tester.pumpAndSettle();
        expect(find.text('关联监控会话'), findsOneWidget);
        expect(find.text('精确匹配'), findsOneWidget);
        expect(find.text('本连接近期调用'), findsOneWidget);

        // 关闭抽屉后通过顶栏右侧设备切换器切至「公司台式机」
        Navigator.of(tester.element(find.text('关联监控会话'))).pop();
        await tester.pumpAndSettle();
        await tester.tap(find.byType(McpHeaderDeviceMenu));
        await tester.pumpAndSettle();
        await tester.tap(find.text('公司台式机').last);
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('routing_card_m-office')), findsOneWidget);
        expect(find.byKey(const ValueKey('routing_card_m-link')), findsNothing);
        expect(createdClients.last.machineId, 'm-office');
      },
    );

    testWidgets(
      '调用日志页对齐分析调用记录页：顶栏右侧含设备切换、展示具体时间（非相对时间）、含时间范围与筛选弹层',
      (tester) async {
        tester.view.physicalSize = const Size(1400, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues(const {'demo_mode': true});
        final prefs = await SharedPreferences.getInstance();

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              mcpGatewayTabProvider.overrideWith((ref) => kMcpTabCalls),
            ],
            child: MaterialApp(
              theme: QingyaTheme.dark(),
              home: const McpGatewayPage(managedByShell: true),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 顶栏右侧含设备切换器，以及时间范围分段、筛选按钮与主/次指标带
        expect(find.byType(McpHeaderDeviceMenu), findsOneWidget);
        expect(find.text('今天'), findsOneWidget);
        expect(find.text('24h'), findsOneWidget);
        expect(find.text('7天'), findsOneWidget);
        expect(find.text('30天'), findsOneWidget);
        expect(find.text('调用次数'), findsOneWidget);
        expect(find.text('成功率'), findsOneWidget);
        expect(find.text('平均耗时'), findsOneWidget);
        expect(find.text('载荷流量'), findsOneWidget);
        // 表格首列为具体时间（HH:mm:ss），不展示“几分钟前/几小时前”
        expect(find.text('时间'), findsOneWidget);
        expect(find.text('代理 / 设备'), findsOneWidget);
        expect(find.textContaining('分钟前'), findsNothing);
        expect(find.textContaining('小时前'), findsNothing);
        expect(
          find.byWidgetPredicate(
            (w) =>
                w is Text &&
                w.data != null &&
                RegExp(r'^\d{2}:\d{2}:\d{2}$').hasMatch(w.data!),
          ),
          findsWidgets,
        );

        // 打开筛选弹层可按状态、服务、项目筛选
        await tester.tap(find.byTooltip('筛选'));
        await tester.pumpAndSettle();
        expect(find.text('筛选调用日志'), findsOneWidget);
        expect(find.text('选择自定义日期'), findsOneWidget);
        await tester.tap(find.text('应用'));
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      '监控会话详情页在 0 次工具调用但已关联活跃网关连接时，展示 MCP 网关连接卡片与实时路由入口',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final fakeRest = _CapturingMcpRestClient();
        final linkedConn = MCPActiveSession(
          sessionId: 'mcp-zero-call-1',
          clientName: 'antigravity-client',
          clientKind: 'antigravity',
          toolCount: 10,
          agentSessionId: 'sess-zero-calls',
          agentSessionName: '新开的对话',
          agentSessionState: 'working',
          agentSlug: 'antigravity',
          linkConfidence: kMCPLinkConfidenceInferred,
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              mcpGatewayRepositoryProvider.overrideWith(
                (ref) => _TestMcpGatewayRepository(
                  ref,
                  fakeRest,
                  initialState: McpGatewayState(
                    machineDetails: {
                      'm-1': MCPMachineDetailResponse(
                        machineId: 'm-1',
                        machineName: '笔记本#家',
                        online: true,
                        override: const MCPDeviceOverride(machineId: 'm-1'),
                        activeSessions: [linkedConn],
                      ),
                    },
                  ),
                ),
              ),
              sessionMcpLinkageProvider.overrideWith(
                (ref, key) async => SessionMcpLinkageData(
                  analytics: const MCPAnalyticsResponse(groupBy: 'tool'),
                  calls: const MCPCallsListResponse(),
                  activeSessions: [linkedConn],
                ),
              ),
            ],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const Scaffold(
                body: SingleChildScrollView(
                  child: SessionMcpCallsCard(
                    machineId: 'm-1',
                    sessionId: 'sess-zero-calls',
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('MCP 网关连接'), findsOneWidget);
        expect(find.text('实时路由 ›'), findsOneWidget);
        expect(find.text('antigravity-client'), findsOneWidget);
        expect(find.textContaining('10 工具'), findsOneWidget);
      },
    );

    test(
      'MCP config mutations reuse injected httpClient, patch state locally, batch project upstreams, and deduplicate WS echoes',
      () async {
        SharedPreferences.setMockInitialValues(const {
          'base_url': 'http://127.0.0.1:18080',
          'api_key': 'test-key',
          'demo_mode': false,
        });
        final prefs = await SharedPreferences.getInstance();

        final requests = <({String method, String path, String body})>[];
        var failNextPut = false;
        const jsonHeaders = {'content-type': 'application/json; charset=utf-8'};
        final mockHttp = MockClient((req) async {
          requests.add((method: req.method, path: req.url.path, body: req.body));
          if (req.method == 'PUT' && failNextPut) {
            failNextPut = false;
            return http.Response(
              '{"error":{"message":"simulated 500"}}',
              500,
              headers: jsonHeaders,
            );
          }
          if (req.method == 'PUT' && req.url.path == '/api/v1/mcp/upstreams/ctx7') {
            final parsed = jsonDecode(req.body) as Map<String, dynamic>;
            return http.Response(
              jsonEncode({
                'ok': true,
                'version': 6,
                'upstream': {...parsed, 'id': 'ctx7', 'scope': 'global'},
              }),
              200,
              headers: jsonHeaders,
            );
          }
          if (req.method == 'PUT' && req.url.path == '/api/v1/mcp/projects/qinya') {
            final parsed = jsonDecode(req.body) as Map<String, dynamic>;
            return http.Response(
              jsonEncode({
                'ok': true,
                'version': 7,
                'project': {...parsed, 'id': 'qinya'},
              }),
              200,
              headers: jsonHeaders,
            );
          }
          if (req.method == 'GET' && req.url.path == '/api/v1/mcp/config') {
            return http.Response(
              jsonEncode({
                'version': 8,
                'settings': const MCPGatewaySettings().toJson(),
                'upstreams': [
                  {
                    'id': 'ctx7',
                    'scope': 'global',
                    'transport': 'streamable_http',
                    'url': 'https://mcp.context7.com/mcp',
                    'enabled': true,
                  },
                ],
                'projects': [
                  {'id': 'qinya', 'name': '轻芽', 'upstreams': []},
                ],
              }),
              200,
              headers: jsonHeaders,
            );
          }
          return http.Response(
            '{"error":{"message":"unexpected ${req.method} ${req.url.path}"}}',
            404,
            headers: jsonHeaders,
          );
        });

        final restClient = RestClient(
          baseUrl: 'http://127.0.0.1:18080',
          apiKey: 'test-key',
          httpClient: mockHttp,
        );
        const project = MCPProject(id: 'qinya', name: '轻芽');
        final initialState = const McpGatewayState(
          initialized: true,
          config: MCPConfigSnapshot(
            version: 5,
            projects: [project],
          ),
        );

        final container = ProviderContainer(
          overrides: [
            sharedPrefsProvider.overrideWithValue(prefs),
            mcpGatewayRepositoryProvider.overrideWith(
              (ref) => _TestMcpGatewayRepository(
                ref,
                restClient,
                initialState: initialState,
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        final repo = container.read(mcpGatewayRepositoryProvider.notifier);

        // 1. 新增全局服务：仅发 1 次 PUT（走注入的复用 client），不触发 /config、/calls、/analytics。
        const ctx7 = MCPUpstreamTemplate(
          id: 'ctx7',
          scope: kMCPScopeGlobal,
          transport: kMCPTransportStreamableHTTP,
          url: 'https://mcp.context7.com/mcp',
          enabled: true,
        );
        await repo.upsertGlobalUpstream(ctx7);
        expect(requests.length, 1);
        expect(requests.single.method, 'PUT');
        expect(requests.single.path, '/api/v1/mcp/upstreams/ctx7');
        expect(container.read(mcpGatewayRepositoryProvider).config?.version, 6);
        expect(
          container.read(mcpGatewayRepositoryProvider).config?.upstreams.map((e) => e.id),
          ['ctx7'],
        );

        // 2. 收到同版本（v6）的 WS 广播回声：直接跳过，0 次额外请求。
        requests.clear();
        repo.onConfigUpdated(version: 6);
        await Future<void>.delayed(const Duration(milliseconds: 520));
        expect(requests, isEmpty);

        // 3. 项目一次添加 3 个服务：合并为单次 PUT /api/v1/mcp/projects/qinya，而非 3 次串行 PUT + 全量刷新。
        const s1 = MCPUpstreamTemplate(
          id: 'svc-a',
          transport: kMCPTransportStdio,
          command: 'a-mcp',
        );
        const s2 = MCPUpstreamTemplate(
          id: 'svc-b',
          transport: kMCPTransportStdio,
          command: 'b-mcp',
        );
        const s3 = MCPUpstreamTemplate(
          id: 'svc-c',
          transport: kMCPTransportStreamableHTTP,
          url: 'https://c.example.com/mcp',
        );
        await repo.addProjectUpstreams(project, const [s1, s2, s3]);
        expect(container.read(mcpGatewayRepositoryProvider).error, isNull);
        expect(requests.length, 1);
        expect(requests.single.method, 'PUT');
        expect(requests.single.path, '/api/v1/mcp/projects/qinya');
        final updatedProj = container
            .read(mcpGatewayRepositoryProvider)
            .config!
            .projects
            .single;
        expect(
          updatedProj.upstreams.map((u) => u.id).toList(),
          ['svc-a', 'svc-b', 'svc-c'],
        );
        expect(container.read(mcpGatewayRepositoryProvider).config?.version, 7);

        // 4. 收到其他端的新版本（v8）WS 推送：仅按需拉取 /api/v1/mcp/config，不触碰 /calls 与 /analytics。
        requests.clear();
        repo.onConfigUpdated(version: 8);
        await Future<void>.delayed(const Duration(milliseconds: 520));
        expect(requests.length, 1);
        expect(requests.single.method, 'GET');
        expect(requests.single.path, '/api/v1/mcp/config');
        expect(container.read(mcpGatewayRepositoryProvider).config?.version, 8);

        // 5. 乐观开关失败时自动回滚并记录错误。
        requests.clear();
        failNextPut = true;
        await repo.toggleGlobalUpstream(ctx7, false);
        expect(requests.length, 1);
        expect(
          container.read(mcpGatewayRepositoryProvider).config!.upstreams.single.enabled,
          isTrue,
        );
        expect(container.read(mcpGatewayRepositoryProvider).error, isNotNull);
      },
    );

    test(
      'runCommandAndWait wakes immediately on WebSocket command_updated without HTTP polling',
      () async {
        var pollCount = 0;
        final mockHttp = MockClient((req) async {
          if (req.method == 'POST' && req.url.path == '/api/v1/machines/m-ws/commands') {
            return http.Response(
              jsonEncode({'command_id': 'cmd-ws-fast', 'status': 'queued'}),
              200,
            );
          }
          if (req.method == 'GET' && req.url.path == '/api/v1/commands/cmd-ws-fast') {
            pollCount++;
            return http.Response(
              jsonEncode({
                'id': 'cmd-ws-fast',
                'machine_id': 'm-ws',
                'app': 'monitor',
                'type': 'mcp_sync_config',
                'status': 'running',
              }),
              200,
            );
          }
          return http.Response('{}', 404);
        });

        final client = RestClient(
          baseUrl: 'http://127.0.0.1:18080',
          apiKey: 'test-key',
          httpClient: mockHttp,
        );

        final future = client.runCommandAndWait(
          machineId: 'm-ws',
          app: 'monitor',
          type: 'mcp_sync_config',
          payload: const {},
          timeout: const Duration(seconds: 5),
          interval: const Duration(milliseconds: 500),
        );

        await Future<void>.delayed(const Duration(milliseconds: 20));
        RestClient.notifyCommandUpdated(
          const MachineCommand(
            id: 'cmd-ws-fast',
            machineId: 'm-ws',
            app: 'monitor',
            type: 'mcp_sync_config',
            status: 'succeeded',
            resultJson: '{"ok":true}',
          ),
        );

        final cmd = await future;
        expect(cmd.isSuccess, isTrue);
        expect(cmd.resultJson, '{"ok":true}');
        expect(pollCount, 0);
      },
    );

    testWidgets(
      'Services tab excludes project-scoped upstreams and never double-counts sleeping/tools',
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
        final ids = [
          'sequential-thinking',
          'fast-context',
          'codegraph',
          'context7',
          'fastctx',
        ];
        final toolCounts = {
          'sequential-thinking': 1,
          'fast-context': 2,
          'codegraph': 1,
          'context7': 2,
          'fastctx': 4,
        };

        final seeded = McpGatewayState(
          initialized: true,
          config: MCPConfigSnapshot(
            version: 5,
            projects: [
              MCPProject(
                id: 'demo-proj',
                name: '示例项目',
                upstreams: [
                  for (final id in ids)
                    MCPUpstreamTemplate(
                      id: id,
                      scope: 'demo-proj',
                      transport: kMCPTransportStdio,
                      command: 'npx',
                      enabled: true,
                    ),
                ],
              ),
            ],
          ),
          overview: const MCPMachinesOverviewResponse(
            configVersion: 5,
            machines: [
              MCPMachineOverviewItem(
                machineId: 'm-home',
                machineName: '笔记本#家',
                platform: 'linux',
                online: true,
                summary: MCPMachineSummary(
                  enabled: true,
                  state: kMCPGatewayStateRunning,
                  listenAddr: '127.0.0.1:18790',
                  upstreamCount: 10,
                  sleepingUpstreams: 10,
                  exposedTools: 20,
                ),
              ),
            ],
          ),
          machineDetails: {
            'm-home': MCPMachineDetailResponse(
              machineId: 'm-home',
              machineName: '笔记本#家',
              platform: 'linux',
              online: true,
              configVersion: 5,
              summary: const MCPMachineSummary(
                enabled: true,
                state: kMCPGatewayStateRunning,
                listenAddr: '127.0.0.1:18790',
                upstreamCount: 10,
                sleepingUpstreams: 10,
                exposedTools: 20,
              ),
              override: MCPDeviceOverride(
                machineId: 'm-home',
                localUpstreams: [
                  for (final id in ids)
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
                for (final id in ids)
                  MCPUpstreamRuntime(
                    serviceId: 'global/$id',
                    scope: kMCPScopeGlobal,
                    upstreamId: id,
                    transport: kMCPTransportStdio,
                    enabled: true,
                    localOnly: true,
                    status: kMCPLifecycleSleeping,
                    exposedTools: toolCounts[id]!,
                    totalTools: toolCounts[id]!,
                  ),
                for (final id in ids)
                  MCPUpstreamRuntime(
                    serviceId: 'demo-proj/$id',
                    scope: 'demo-proj',
                    upstreamId: id,
                    transport: kMCPTransportStdio,
                    enabled: true,
                    localOnly: false,
                    status: kMCPLifecycleSleeping,
                    exposedTools: toolCounts[id]!,
                    totalTools: toolCounts[id]!,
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
              mcpServicesDeviceFilterProvider.overrideWith((ref) => null),
              mcpGatewayTabProvider.overrideWith((ref) => kMcpTabServices),
              mcpGatewayRepositoryProvider.overrideWith(
                (ref) => _TestMcpGatewayRepository(
                  ref,
                  fakeClient,
                  initialState: seeded,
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

        // 项目专属服务绝不混入 MCP管理 列表，计数与顶部统计只按默认作用域的 5 个服务 / 10 个工具计算
        expect(find.text('MCP管理 (5)'), findsOneWidget);
        expect(find.text('MCP服务（5）'), findsOneWidget);
        expect(find.text('0 运行 · 5 休眠 · 10 工具'), findsOneWidget);
        expect(find.text('全设备共享'), findsNothing);
        expect(find.byType(Switch), findsNWidgets(5));
      },
    );

    testWidgets(
      'Services tab aggregates multi-device services, merges global+local overlap, filters by device, and reverts local copy in detail drawer',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 860);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues(const {
          'base_url': 'http://127.0.0.1:18080',
          'api_key': 'test-key',
          'demo_mode': false,
        });
        final prefs = await SharedPreferences.getInstance();

        final putOverrideBodies = <Map<String, dynamic>>[];
        final mockHttp = MockClient((req) async {
          if (req.method == 'PUT' &&
              req.url.path == '/api/v1/mcp/machines/m-linux/override') {
            final body = jsonDecode(req.body) as Map<String, dynamic>;
            putOverrideBodies.add(body);
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'ok': true,
                  'version': 9,
                  'override': {
                    'machine_id': 'm-linux',
                    'local_upstreams': body['local_upstreams'] ?? const [],
                  },
                }),
              ),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response('{}', 404);
        });
        final restClient = RestClient(
          baseUrl: 'http://127.0.0.1:18080',
          apiKey: 'test-key',
          httpClient: mockHttp,
        );

        const globalCtx7 = MCPUpstreamTemplate(
          id: 'context7',
          scope: kMCPScopeGlobal,
          title: 'Context7',
          transport: kMCPTransportStreamableHTTP,
          url: 'https://context7.example/mcp',
          enabled: true,
        );
        const linuxLocalCtx7 = MCPUpstreamTemplate(
          id: 'context7',
          scope: kMCPScopeGlobal,
          title: 'Context7',
          transport: kMCPTransportStdio,
          command: 'npx',
          args: ['-y', '@upstash/context7-mcp'],
          enabled: true,
        );
        const macOnlySvc = MCPUpstreamTemplate(
          id: 'mac-notes',
          scope: kMCPScopeGlobal,
          title: 'Mac 备忘录',
          transport: kMCPTransportStdio,
          command: 'mac-notes-mcp',
          enabled: true,
        );
        const linuxOnlySvc = MCPUpstreamTemplate(
          id: 'linux-docker',
          scope: kMCPScopeGlobal,
          title: 'Linux 容器',
          transport: kMCPTransportStdio,
          command: 'docker-mcp',
          enabled: true,
        );

        final seeded = McpGatewayState(
          initialized: true,
          config: const MCPConfigSnapshot(
            version: 8,
            upstreams: [globalCtx7],
            projects: [
              MCPProject(
                id: 'proj-x',
                name: '隔离项目',
                upstreams: [
                  MCPUpstreamTemplate(
                    id: 'context7',
                    scope: 'proj-x',
                    transport: kMCPTransportStdio,
                    command: 'npx',
                    enabled: true,
                  ),
                ],
              ),
            ],
            deviceOverrides: [
              MCPDeviceOverride(
                machineId: 'm-mac',
                localUpstreams: [macOnlySvc],
              ),
              MCPDeviceOverride(
                machineId: 'm-linux',
                localUpstreams: [linuxLocalCtx7, linuxOnlySvc],
              ),
            ],
          ),
          overview: const MCPMachinesOverviewResponse(
            configVersion: 8,
            machines: [
              MCPMachineOverviewItem(
                machineId: 'm-mac',
                machineName: 'MacBook',
                platform: 'macos',
                online: true,
                summary: MCPMachineSummary(
                  enabled: true,
                  state: kMCPGatewayStateRunning,
                  listenAddr: '127.0.0.1:18790',
                ),
              ),
              MCPMachineOverviewItem(
                machineId: 'm-linux',
                machineName: 'Linux-Dev',
                platform: 'linux',
                online: true,
                summary: MCPMachineSummary(
                  enabled: true,
                  state: kMCPGatewayStateRunning,
                  listenAddr: '127.0.0.1:18790',
                ),
              ),
            ],
          ),
          machineDetails: {
            'm-mac': const MCPMachineDetailResponse(
              machineId: 'm-mac',
              machineName: 'MacBook',
              platform: 'macos',
              online: true,
              configVersion: 8,
              override: MCPDeviceOverride(
                machineId: 'm-mac',
                localUpstreams: [macOnlySvc],
              ),
              upstreams: [
                MCPUpstreamRuntime(
                  serviceId: 'global/context7',
                  scope: kMCPScopeGlobal,
                  upstreamId: 'context7',
                  title: 'Context7',
                  transport: kMCPTransportStreamableHTTP,
                  enabled: true,
                  localOnly: false,
                  status: kMCPLifecycleRunning,
                  exposedTools: 2,
                  totalTools: 2,
                ),
                MCPUpstreamRuntime(
                  serviceId: 'global/mac-notes',
                  scope: kMCPScopeGlobal,
                  upstreamId: 'mac-notes',
                  title: 'Mac 备忘录',
                  transport: kMCPTransportStdio,
                  enabled: true,
                  localOnly: true,
                  status: kMCPLifecycleSleeping,
                  exposedTools: 1,
                  totalTools: 1,
                ),
              ],
            ),
            'm-linux': const MCPMachineDetailResponse(
              machineId: 'm-linux',
              machineName: 'Linux-Dev',
              platform: 'linux',
              online: true,
              configVersion: 8,
              override: MCPDeviceOverride(
                machineId: 'm-linux',
                localUpstreams: [linuxLocalCtx7, linuxOnlySvc],
              ),
              upstreams: [
                MCPUpstreamRuntime(
                  serviceId: 'global/context7',
                  scope: kMCPScopeGlobal,
                  upstreamId: 'context7',
                  title: 'Context7',
                  transport: kMCPTransportStdio,
                  enabled: true,
                  localOnly: true,
                  status: kMCPLifecycleSleeping,
                  exposedTools: 2,
                  totalTools: 2,
                ),
                MCPUpstreamRuntime(
                  serviceId: 'global/linux-docker',
                  scope: kMCPScopeGlobal,
                  upstreamId: 'linux-docker',
                  title: 'Linux 容器',
                  transport: kMCPTransportStdio,
                  enabled: true,
                  localOnly: true,
                  status: kMCPLifecycleSleeping,
                  exposedTools: 3,
                  totalTools: 3,
                ),
                MCPUpstreamRuntime(
                  serviceId: 'proj-x/context7',
                  scope: 'proj-x',
                  upstreamId: 'context7',
                  transport: kMCPTransportStdio,
                  enabled: true,
                  localOnly: false,
                  status: kMCPLifecycleSleeping,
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
              mcpSelectedMachineIdProvider.overrideWith((ref) => 'm-mac'),
              mcpServicesDeviceFilterProvider.overrideWith((ref) => null),
              mcpGatewayTabProvider.overrideWith((ref) => kMcpTabServices),
              mcpGatewayRepositoryProvider.overrideWith(
                (ref) => _TestMcpGatewayRepository(
                  ref,
                  restClient,
                  initialState: seeded,
                ),
              ),
            ],
            child: MaterialApp(
              theme: QingyaTheme.dark(),
              home: const McpGatewayPage(initialMachineId: 'm-mac'),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 1. 当前设备 MacBook 视角：展示 MacBook 生效的 2 项服务（全局 context7 + Mac 备忘录），不展示项目服务或其他设备专属服务
        expect(find.byType(McpHeaderDeviceMenu), findsOneWidget);
        expect(find.text('MCP管理 (2)'), findsOneWidget);
        expect(find.text('MCP服务（2）'), findsOneWidget);
        expect(find.text('Context7'), findsOneWidget);
        expect(find.text('Mac 备忘录'), findsOneWidget);
        expect(find.text('Linux 容器'), findsNothing);

        // 2. 通过顶栏右侧设备切换器切到 Linux-Dev：只看 Linux-Dev 生效的 2 项，同名项标注「覆盖全局」
        await tester.tap(find.byType(McpHeaderDeviceMenu));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Linux-Dev').last);
        await tester.pumpAndSettle();

        expect(find.text('MCP管理 (2)'), findsOneWidget);
        expect(find.text('MCP服务（2）'), findsOneWidget);
        expect(find.text('覆盖全局'), findsOneWidget);
        expect(find.text('Mac 备忘录'), findsNothing);
        expect(find.text('Linux 容器'), findsOneWidget);

        // 3. 点击 Context7 打开详情抽屉，切至「各设备 (2)」并删掉 Linux 本机版恢复全局
        await tester.tap(find.text('Context7'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('各设备 (2)'));
        await tester.pumpAndSettle();
        expect(find.text('全局版'), findsOneWidget);
        expect(find.text('本机版 · 覆盖全局'), findsOneWidget);

        await tester.tap(find.text('删掉本机版恢复全局'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认恢复'));
        await tester.pumpAndSettle();

        expect(putOverrideBodies.length, 1);
        final remainingLocals =
            (putOverrideBodies.single['local_upstreams'] as List)
                .cast<Map<String, dynamic>>();
        expect(remainingLocals.map((e) => e['id']).toList(), ['linux-docker']);
        expect(find.text('本机版 · 覆盖全局'), findsNothing);
      },
    );

    testWidgets(
      'Device network proxy sheet auto-detects system proxy, supports quick-fill, tests connectivity, and saves cleanly',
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

        expect(
          redactMcpProxyUrl('http://user:secret@127.0.0.1:7890'),
          'http://user:***@127.0.0.1:7890',
        );

        const machine = MCPMachineOverviewItem(
          machineId: 'm-win',
          machineName: 'Win-Workstation',
          platform: 'windows',
          online: true,
        );
        const initialOverride = MCPDeviceOverride(
          machineId: 'm-win',
          listenPort: 19888,
          projectRoots: {'proj-a': 'D:\\code\\proj-a'},
        );

        MCPDeviceOverride? saved;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              mcpGatewayRepositoryProvider.overrideWith(
                (ref) => _TestMcpGatewayRepository(
                  ref,
                  fakeClient,
                  initialState: const McpGatewayState(initialized: true),
                ),
              ),
            ],
            child: MaterialApp(
              theme: QingyaTheme.dark(),
              home: Builder(
                builder: (ctx) => Scaffold(
                  body: Center(
                    child: FilledButton(
                      onPressed: () async {
                        saved = await showMcpDeviceProxySheet(
                          ctx,
                          machine: machine,
                          initial: initialOverride,
                        );
                      },
                      child: const Text('打开代理设置'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('打开代理设置'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 1. 打开后自动触发设备系统代理探测并展示来源和地址
        expect(
          fakeClient.commands.any((c) => c.type == 'mcp_detect_proxy'),
          isTrue,
        );
        expect(find.text('检测到本机代理（Windows 系统代理）'), findsOneWidget);
        expect(find.text('http://127.0.0.1:7897'), findsOneWidget);

        // 2. 点击「一键填入」自动切至自定义代理并回填地址与白名单
        await tester.tap(find.text('一键填入'));
        await tester.pumpAndSettle();
        expect(find.text('代理地址'), findsOneWidget);

        // 3. 点击「测试连接」向监测端下发 mcp_test_proxy 并展示连通结果
        await tester.tap(find.text('测试连接'));
        await tester.pumpAndSettle();
        final testCmd = fakeClient.commands.firstWhere(
          (c) => c.type == 'mcp_test_proxy',
        );
        final testMcp = testCmd.payload['mcp'] as Map<String, dynamic>;
        expect(testMcp['proxy']['mode'], kMCPProxyModeCustom);
        expect(testMcp['proxy']['url'], 'http://127.0.0.1:7897');
        expect(
          find.textContaining('连通正常 · HTTP 200 · 128 ms · 经由 http://127.0.0.1:7897'),
          findsOneWidget,
        );

        // 4. 保存代理配置并保留原有单机端口与目录映射
        await tester.tap(find.text('保存代理配置'));
        await tester.pumpAndSettle();
        expect(saved, isNotNull);
        expect(saved!.listenPort, 19888);
        expect(saved!.projectRoots['proj-a'], 'D:\\code\\proj-a');
        expect(saved!.proxy?.mode, kMCPProxyModeCustom);
        expect(saved!.proxy?.url, 'http://127.0.0.1:7897');
        expect(saved!.toJson()['proxy']['url'], 'http://127.0.0.1:7897');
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
    if (type == 'mcp_detect_proxy') {
      return MachineCommand(
        id: 'cmd-detect-proxy',
        machineId: machineId,
        app: 'monitor',
        type: type,
        status: 'succeeded',
        resultJson:
            '{"detected": true, "source": "windows_registry", "url": "http://127.0.0.1:7897", "http_url": "http://127.0.0.1:7897", "https_url": "http://127.0.0.1:7897", "no_proxy": "localhost,127.0.0.1,::1"}',
      );
    }
    if (type == 'mcp_test_proxy') {
      final mcp = payload['mcp'] as Map<String, dynamic>? ?? const {};
      final proxy = mcp['proxy'] as Map<String, dynamic>? ?? const {};
      final effUrl = proxy['url'] as String? ?? 'http://127.0.0.1:7897';
      return MachineCommand(
        id: 'cmd-test-proxy',
        machineId: machineId,
        app: 'monitor',
        type: type,
        status: 'succeeded',
        resultJson: jsonEncode({
          'ok': true,
          'mode': proxy['mode'] ?? kMCPProxyModeSystem,
          'target_url': mcp['test_url'] ?? kMCPDefaultProxyTestUrl,
          'effective_proxy': effUrl,
          'proxy_source': 'custom',
          'status_code': 200,
          'latency_ms': 128,
          'system_proxy': {
            'detected': true,
            'source': 'windows_registry',
            'url': 'http://127.0.0.1:7897',
          },
        }),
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

class _FakeMcpLiveWsClient extends McpLiveRoutingWsClient {
  _FakeMcpLiveWsClient({
    required super.baseUrl,
    required super.apiKey,
    required super.machineId,
  });

  int connectCalls = 0;
  int disposeCalls = 0;

  @override
  void connect() {
    connectCalls++;
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
  }
}
