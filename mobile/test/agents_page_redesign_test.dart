import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/models/skill_models.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/mcp_repository.dart';
import 'package:qingya/data/repo/skill_repository.dart';
import 'package:qingya/domain/mcp_models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/pages/agents_page.dart';
import 'package:qingya/ui/pages/projects_page.dart';
import 'package:qingya/ui/widgets/skills/skills_library_tab.dart';
import 'package:qingya/ui/widgets/workspace/workspace_master_detail.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('MCPAgentVisibilityRules supports only/deny visibility and round-trip toggles', () {
    const open = MCPAgentVisibilityRules();
    expect(open.isVisibleTo('antigravity'), isTrue);

    final denied = open.withAgentEnabled('agy', false);
    expect(denied.only, isEmpty);
    expect(denied.deny, ['antigravity']);
    expect(denied.isVisibleTo('antigravity'), isFalse);
    expect(denied.isVisibleTo('codex'), isTrue);
    expect(MCPAgentVisibilityRules.fromJson(denied.toJson()).deny, ['antigravity']);

    final reEnabled = denied.withAgentEnabled('antigravity', true);
    expect(reEnabled.deny, isEmpty);
    expect(reEnabled.isVisibleTo('antigravity'), isTrue);

    const onlyOne = MCPAgentVisibilityRules(only: ['antigravity']);
    final disabledOnly = onlyOne.withAgentEnabled('antigravity', false);
    expect(disabledOnly.only, ['antigravity']);
    expect(disabledOnly.deny, ['antigravity']);
    expect(disabledOnly.isVisibleTo('antigravity'), isFalse);
    expect(disabledOnly.isVisibleTo('codex'), isFalse);

    // 回归：MCPUpstreamTemplate.toJson() 在 only 为空、仅 deny 非空时必须保留 agents 字段。
    final tplWithDeny = MCPUpstreamTemplate(
      id: 'codegraph',
      scope: kMCPScopeGlobal,
      transport: kMCPTransportStdio,
      command: 'npx',
      agents: denied,
    );
    final rawJson = tplWithDeny.toJson();
    expect(rawJson['agents'], isA<Map<String, dynamic>>());
    final roundTripped = MCPUpstreamTemplate.fromJson(rawJson);
    expect(roundTripped.agents.deny, ['antigravity']);
    expect(roundTripped.agents.isVisibleTo('antigravity'), isFalse);
    expect(roundTripped.agents.isVisibleTo('codex'), isTrue);
  });

  testWidgets(
    'AgentsPage renders desktop Master-Detail shell without rail switch wall, supports filters and 3-tab detail pane, and adapts to 360px mobile without overflow',
    (tester) async {
      SharedPreferences.setMockInitialValues(const {'demo_mode': true});
      final prefs = await SharedPreferences.getInstance();

      // 1. 桌面宽屏：验证脉冲摘要、主从双栏、无列表开关墙与左侧底部「添加更多代理」入口
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final container = ProviderContainer(
        overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: QingyaTheme.light(),
            home: const AgentsPage(managedByShell: true),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('Agent代理'), findsOneWidget);
      expect(find.text('个代理'), findsOneWidget);
      expect(find.byType(WorkspaceMasterDetailShell), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(WorkspaceMasterRailTile),
          matching: find.byType(Switch),
        ),
        findsNothing,
      );
      expect(find.text('添加更多代理'), findsOneWidget);
      expect(find.text('全部'), findsOneWidget);
      expect(find.text('在线'), findsWidgets);
      expect(find.text('含技能'), findsOneWidget);

      // 切换到「在线」筛选：仅展示在线代理并隐藏左侧底部添加入口
      await tester.tap(find.text('在线').last);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('添加更多代理'), findsNothing);

      // 切回「全部」
      await tester.tap(find.text('全部'));
      await tester.pumpAndSettle();
      expect(find.text('添加更多代理'), findsOneWidget);

      // 在左侧列表选中 Claude Code，右侧常驻详情区展示双能力开关与三页签（基础信息 | MCP管理 | SKILL管理）
      final claudeRail = find.descendant(
        of: find.byType(WorkspaceMasterRailTile),
        matching: find.text('Claude Code'),
      );
      await tester.tap(claudeRail);
      await tester.pumpAndSettle();
      expect(find.text('MCP 网关接入'), findsOneWidget);
      expect(find.text('技能目录同步'), findsOneWidget);
      expect(find.text('基础信息'), findsOneWidget);
      expect(find.textContaining('MCP管理'), findsOneWidget);
      expect(find.textContaining('SKILL管理'), findsOneWidget);

      // 切换到 MCP管理 页签并切换列表中的 MCP 服务开关
      await tester.tap(find.textContaining('MCP管理').last);
      await tester.pumpAndSettle();
      expect(find.textContaining('项 MCP 服务'), findsOneWidget);
      final mcpSwitches = find.byType(Switch);
      final firstMcpBefore = container
          .read(mcpGatewayRepositoryProvider)
          .config!
          .upstreams
          .first
          .agents
          .isVisibleTo('claude-code');
      await tester.tap(mcpSwitches.last);
      await tester.pumpAndSettle();
      final mcpAfterList = container
          .read(mcpGatewayRepositoryProvider)
          .config!
          .upstreams;
      expect(
        mcpAfterList.any(
          (u) => u.agents.isVisibleTo('claude-code') != firstMcpBefore,
        ),
        isTrue,
      );

      // 切换到 SKILL管理 页签并切换一个 SKILL 分配开关
      await tester.tap(find.textContaining('SKILL管理').last);
      await tester.pumpAndSettle();
      expect(find.textContaining('项 SKILL'), findsOneWidget);
      final skillRepoBefore = container.read(skillRepositoryProvider);
      final skillSwitch = find.byType(Switch).last;
      await tester.tap(skillSwitch);
      await tester.pumpAndSettle();
      final skillRepoAfter = container.read(skillRepositoryProvider);
      final anyChanged = skillRepoAfter.skills
          .where((s) => s.scope == kSkillScopeGlobal)
          .any(
            (s) =>
                skillRepoAfter.isAssignedEnabled(
                  s.id,
                  'claude-code',
                  scope: kSkillScopeGlobal,
                ) !=
                skillRepoBefore.isAssignedEnabled(
                  s.id,
                  'claude-code',
                  scope: kSkillScopeGlobal,
                ),
          );
      expect(anyChanged, isTrue);

      // 2. 手机 360px + 1.25x 字号：自动回退卡片模式、无溢出且只读模式不渲染桌面主从双栏
      tester.view.physicalSize = const Size(360, 800);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
          child: MaterialApp(
            theme: QingyaTheme.dark(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(1.25),
              ),
              child: child!,
            ),
            home: const AgentsPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(WorkspaceMasterDetailShell), findsNothing);
      expect(find.text('添加更多代理'), findsNothing);
      expect(find.text('代理开关与配置请在桌面端操作'), findsOneWidget);
    },
  );

  testWidgets(
    'SkillsLibraryTab truncates long skill descriptions and attaches full-text Tooltip',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const longDesc =
          'Review the changes since a fixed point (commit, branch, tag, or merge-base) along two axes: Standards and Spec compliance across the entire repository.';
      final state = SkillState(
        initialized: true,
        config: const SkillConfigSnapshot(
          version: 1,
          skills: [
            SkillRecord(
              id: 'sk-long',
              slug: 'code-review',
              name: 'code-review',
              description: longDesc,
              scope: kSkillScopeGlobal,
              enabled: true,
            ),
          ],
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: QingyaTheme.dark(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: SkillsLibraryTab(
                  state: state,
                  machine: const SkillMachineStatus(
                    machineId: 'm-1',
                    machineName: 'Test-PC',
                    online: true,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text(longDesc), findsNothing);
      expect(
        find.textContaining('Review the changes since a fixed point'),
        findsOneWidget,
      );
      expect(find.byTooltip(longDesc), findsOneWidget);
    },
  );

  testWidgets(
    'ProjectsPage renders desktop Master-Detail shell, switches & deletes project inline without popping page, and adapts to 360px mobile without overflow',
    (tester) async {
      SharedPreferences.setMockInitialValues(const {'demo_mode': true});
      final prefs = await SharedPreferences.getInstance();

      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final container = ProviderContainer(
        overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: QingyaTheme.light(),
            home: const ProjectsPage(managedByShell: true),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('项目覆写'), findsOneWidget);
      expect(find.byType(WorkspaceMasterDetailShell), findsOneWidget);
      expect(find.text('新建更多项目'), findsOneWidget);
      expect(find.text('基础信息'), findsOneWidget);
      expect(find.textContaining('MCP管理'), findsOneWidget);
      expect(find.textContaining('SKILL管理'), findsOneWidget);

      // 切换三级页签验证「MCP管理」与「SKILL管理」编辑入口
      await tester.tap(find.textContaining('MCP管理').last);
      await tester.pumpAndSettle();
      expect(find.text('添加专属服务'), findsOneWidget);

      await tester.tap(find.textContaining('SKILL管理').last);
      await tester.pumpAndSettle();
      expect(find.text('添加技能'), findsOneWidget);

      await tester.tap(find.text('基础信息'));
      await tester.pumpAndSettle();

      // 切换左侧不同项目，右侧详情同步刷新
      final railTiles = find.byType(WorkspaceMasterRailTile);
      if (railTiles.evaluate().length >= 2) {
        await tester.tap(railTiles.at(1));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }

      // 在内嵌详情区删除项目不会错误弹出整个页面
      final beforeCount =
          container.read(mcpGatewayRepositoryProvider).config?.projects.length ??
              0;
      await tester.ensureVisible(find.text('删除项目'));
      await tester.tap(find.text('删除项目'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认删除'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(ProjectsPage), findsOneWidget);
      final afterCount =
          container.read(mcpGatewayRepositoryProvider).config?.projects.length ??
              0;
      expect(afterCount, lessThan(beforeCount));

      // 手机 360px：自动回退卡片模式，无溢出
      tester.view.physicalSize = const Size(360, 800);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
          child: MaterialApp(
            theme: QingyaTheme.dark(),
            home: const ProjectsPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(WorkspaceMasterDetailShell), findsNothing);
      expect(find.text('项目配置请在桌面端操作'), findsOneWidget);
    },
  );
}
