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
import 'package:qingya/ui/widgets/skills/skills_library_tab.dart';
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
  });

  testWidgets(
    'AgentsPage renders Qingya pulse bar, quick filters, ghost add card, 3-tab detail drawer, and adapts to 360px mobile without overflow',
    (tester) async {
      SharedPreferences.setMockInitialValues(const {'demo_mode': true});
      final prefs = await SharedPreferences.getInstance();

      // 1. 桌面宽屏：验证脉冲摘要、筛选切换与末尾虚线「添加更多代理」占位卡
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
      expect(find.text('添加更多代理'), findsOneWidget);
      expect(find.text('全部'), findsOneWidget);
      expect(find.text('在线'), findsWidgets);
      expect(find.text('含技能'), findsOneWidget);

      // 切换到「在线」筛选：仅展示在线代理并隐藏末尾占位卡
      await tester.tap(find.text('在线').last);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('添加更多代理'), findsNothing);

      // 切回「全部」
      await tester.tap(find.text('全部'));
      await tester.pumpAndSettle();
      expect(find.text('添加更多代理'), findsOneWidget);

      // 打开 Claude Code 详情抽屉，验证三页签（基础信息 | MCP管理 | SKILL管理）及快捷开关联动
      await tester.tap(find.text('Claude Code').first);
      await tester.pumpAndSettle();
      expect(find.text('基础信息'), findsOneWidget);
      expect(find.textContaining('MCP管理'), findsOneWidget);
      expect(find.textContaining('SKILL管理'), findsOneWidget);
      expect(find.text('接管能力'), findsOneWidget);

      // 切换到 MCP管理 页签并切换第一个 MCP 服务开关
      await tester.tap(find.textContaining('MCP管理').last);
      await tester.pumpAndSettle();
      expect(find.textContaining('项 MCP 服务'), findsOneWidget);
      final mcpSwitchFinder = find.descendant(
        of: find.byType(Dialog),
        matching: find.byType(Switch),
      );
      final mcpSwitches = mcpSwitchFinder.evaluate().isNotEmpty
          ? mcpSwitchFinder
          : find.byType(Switch);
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

      await tester.tap(find.byTooltip('关闭').last);
      await tester.pumpAndSettle();

      // 2. 手机 360px + 1.25x 字号：无溢出且只读模式不渲染虚线添加占位卡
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
}
