import 'package:flutter/material.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/app.dart';
import 'package:qingya/data/models/skill_models.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/skill_repository.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/pages/devices_page.dart';
import 'package:qingya/ui/pages/settings_page.dart';
import 'package:qingya/ui/pages/skills_page.dart';
import 'package:qingya/ui/widgets/common/desktop_only_hint_card.dart';
import 'package:qingya/ui/widgets/common/header_device_menu.dart';
import 'package:qingya/ui/widgets/common/liquid_nav_bar.dart';
import 'package:qingya/ui/widgets/mcp/mcp_common_widgets.dart';
import 'package:qingya/ui/widgets/skills/skill_common_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('skill_models & helpers contract', () {
    test('validSkillSlug and parsers align with Go pkg/apitypes/skills.go', () {
      expect(validSkillSlug('git-hygiene'), isTrue);
      expect(validSkillSlug('skill_v2'), isTrue);
      expect(validSkillSlug(''), isFalse);
      expect(validSkillSlug('synced'), isFalse);
      expect(validSkillSlug('.system'), isFalse);
      expect(validSkillSlug('../escape'), isFalse);
      expect(validSkillSlug('UpperCase'), isFalse);

      expect(parseSkillTabParam('library'), kSkillTabLibrary);
      expect(parseSkillTabParam('discover'), kSkillTabDiscover);
      expect(parseSkillTabParam('agents'), kSkillTabAgents);
      expect(parseSkillTabParam('unknown'), isNull);
      expect(parseSettingsSection('skills'), SettingsSection.skills);
      expect(parseSettingsSection('skill'), SettingsSection.skills);
    });

    test('JSON round-trip matches Go wire field names', () {
      const settings = SkillSettings(
        configVersion: 5,
        defaultDeployMode: kSkillDeployModeAuto,
        enablePublicMarkets: false,
        autoCheckUpdates: false,
        blockHighRiskByDefault: true,
        agentDeployModes: {'opencode': kSkillDeployModeCopy},
      );
      final parsedSettings = SkillSettings.fromJson(settings.toJson());
      expect(parsedSettings.configVersion, 5);
      expect(parsedSettings.enablePublicMarkets, isFalse);
      expect(parsedSettings.autoCheckUpdates, isFalse);
      expect(parsedSettings.agentDeployModes['opencode'], kSkillDeployModeCopy);

      const payload = SkillCommandPayload(
        skillId: 'sk-1',
        relativePath: 'scripts/run.sh',
        conflictAction: kSkillConflictActionKeepLocal,
      );
      final wrapped = payload.toCommandPayload();
      expect(wrapped['skill'], isA<Map<String, dynamic>>());
      expect(wrapped['skill']['skill_id'], 'sk-1');
      expect(wrapped['skill']['relative_path'], 'scripts/run.sh');
      expect(wrapped['skill']['conflict_action'], 'keep_local');

      const installReq = SkillInstallRequest(
        slug: 'my-skill',
        scope: kSkillScopeGlobal,
        bundleSha256: 'abc123',
        allowHighRisk: true,
      );
      final installJson = installReq.toJson();
      expect(installJson['allow_high_risk'], isTrue);
      expect(installJson['confirm_high_risk'], isTrue);

      // 回归校验 #1：清空 agent_deploy_modes / custom_clients 时仍显式输出空集合，避免 PATCH/merge 无法清空
      const clearedSettings = SkillSettings(
        agentDeployModes: {},
        customClients: [],
      );
      final clearedJson = clearedSettings.toJson();
      expect(clearedJson.containsKey('agent_deploy_modes'), isTrue);
      expect(clearedJson['agent_deploy_modes'], isEmpty);
      expect(clearedJson.containsKey('custom_clients'), isTrue);
      expect(clearedJson['custom_clients'], isEmpty);

      // 回归校验 #2：device_local 技能的分配矩阵作用域必须规范化为 global（搭配 machine_id），防止服务端返回 HTTP 400
      expect(
        normalizeSkillAssignmentScope(kSkillScopeDeviceLocal),
        kSkillScopeGlobal,
      );
      expect(
        normalizeSkillAssignmentScope(kSkillScopeProject),
        kSkillScopeProject,
      );
      const localAssign = SkillAssignment(
        skillId: 'skill-internal-deploy',
        machineId: 'm-linux',
        clientId: 'antigravity',
        scope: kSkillScopeDeviceLocal,
        enabled: true,
      );
      final localAssignJson = localAssign.toJson();
      expect(localAssignJson['scope'], kSkillScopeGlobal);
      expect(localAssignJson['machine_id'], 'm-linux');
      expect(localAssignJson.containsKey('project_id'), isFalse);
    });
  });

  group('Skills Management Desktop & Mobile UI', () {
    Future<SharedPreferences> demoPrefs() async {
      SharedPreferences.setMockInitialValues(const {'demo_mode': true});
      return SharedPreferences.getInstance();
    }

    testWidgets(
      'Desktop sidebar renders 技能管理 3-tab group, switches tabs, and mobile bottom bar remains 4 items',
      (tester) async {
        tester.view.physicalSize = const Size(1440, 960);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final prefs = await demoPrefs();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
            child: const QingyaApp(),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 桌面侧栏出现「技能管理」分组与 3 项直达入口
        expect(find.text('技能管理'), findsOneWidget);
        expect(find.text('技能库'), findsOneWidget);
        expect(find.text('发现安装'), findsOneWidget);
        expect(find.text('代理目录'), findsOneWidget);

        // 切至「技能库」：验证 1360 版心数据表、顶栏设备切换器与一键导入按钮
        await tester.tap(find.text('技能库'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(QingyaHeaderDeviceMenu), findsOneWidget);
        expect(find.byType(McpDataTableCard), findsOneWidget);
        expect(find.text('一键导入'), findsOneWidget);
        expect(find.text('检查更新'), findsOneWidget);
        expect(find.text('Git 提交规范与审查'), findsOneWidget);

        // 打开一键扫描去重导入向导，验证 SHA-256 重复副本自动去重提示
        await tester.tap(find.text('一键导入'));
        await tester.pumpAndSettle();
        expect(find.textContaining('一键扫描去重导入'), findsOneWidget);
        expect(find.textContaining('2 份相同内容 · 自动去重'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        // 切至「发现安装」
        await tester.tap(find.text('发现安装'));
        await tester.pumpAndSettle();
        expect(find.text('万能来源粘贴安装'), findsOneWidget);
        expect(find.text('在线技能市场检索'), findsOneWidget);
        expect(find.text('自定义私有 Git 源'), findsOneWidget);

        // 切至「代理目录」并切换设备至 Linux-Dev 查看 Orca / WSL 分组标签与快照回滚
        await tester.tap(find.text('代理目录'));
        await tester.pumpAndSettle();
        expect(find.text('本机中央受管库'), findsOneWidget);
        expect(find.text('自定义代理技能目录'), findsOneWidget);

        await tester.tap(find.byType(QingyaHeaderDeviceMenu));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Linux-Dev').last);
        await tester.pumpAndSettle();
        expect(find.textContaining('Orca · work-account'), findsOneWidget);
        expect(find.textContaining('WSL · Ubuntu-24.04'), findsOneWidget);
        expect(find.text('跨界强制副本'), findsOneWidget);

        // 打开滚动快照回滚抽屉
        await tester.tap(find.text('快照回滚').first);
        await tester.pumpAndSettle();
        expect(find.textContaining('技能目录滚动快照'), findsOneWidget);
        expect(find.text('回滚'), findsWidgets);
        await tester.tap(find.byTooltip('关闭').last);
        await tester.pumpAndSettle();

        // 切到手机窄屏，验证底部 LiquidGlassNavBar 仍严格保持 4 项
        tester.view.physicalSize = const Size(390, 844);
        await tester.pumpAndSettle();
        final navBarFinder = find.byType(LiquidGlassNavBar);
        if (navBarFinder.evaluate().isNotEmpty) {
          final navBar = tester.widget<LiquidGlassNavBar>(navBarFinder);
          expect(navBar.items.length, 4);
        }
      },
    );

    testWidgets(
      'Detail drawer supports SKILL.md preview/source toggle, shared dir hint, 3-way conflict resolution & QingyaDrawerStack file drilldown',
      (tester) async {
        tester.view.physicalSize = const Size(1400, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final prefs = await demoPrefs();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
            child: MaterialApp(
              theme: QingyaTheme.dark(),
              home: const SkillsPage(
                initialMachineId: 'm-mac',
                initialTab: kSkillTabLibrary,
                managedByShell: true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 打开「Git 提交规范与审查」详情抽屉
        await tester.tap(find.text('Git 提交规范与审查'));
        await tester.pumpAndSettle();
        expect(find.byType(MarkdownBody), findsOneWidget);
        expect(find.text('源码'), findsOneWidget);

        // 切换为源码视图，确认展示 Frontmatter 原文
        await tester.tap(find.text('源码'));
        await tester.pumpAndSettle();
        expect(find.byType(MarkdownBody), findsNothing);
        expect(find.textContaining('name: git-hygiene'), findsOneWidget);

        // 切换至「代理与分发」：验证共享目录引用计数提示与代理开关
        await tester.tap(find.text('代理与分发'));
        await tester.pumpAndSettle();
        expect(find.text('共享物理目录引用计数联动'), findsOneWidget);
        expect(find.textContaining('/Users/dev/.agents/skills'), findsOneWidget);
        expect(find.byType(Switch), findsWidgets);

        // 切换至「文件清单」并下钻查看 scripts/check_secrets.sh（QingyaDrawerStack 同抽屉叠层）
        await tester.tap(find.textContaining('文件清单'));
        await tester.pumpAndSettle();
        expect(find.text('scripts/check_secrets.sh'), findsOneWidget);
        await tester.tap(find.text('scripts/check_secrets.sh'));
        await tester.pumpAndSettle();
        expect(find.textContaining('Blocked: staged .env file detected'),
            findsOneWidget);

        // 关闭抽屉，切换至 Linux-Dev 查看「内网灰度发布清单」并执行冲突三选一处理
        Navigator.of(tester.element(find.text('scripts/check_secrets.sh').first))
            .pop();
        await tester.pumpAndSettle();
        await tester.tap(find.byType(QingyaHeaderDeviceMenu));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Linux-Dev').last);
        await tester.pumpAndSettle();

        await tester.tap(find.text('内网灰度发布清单'));
        await tester.pumpAndSettle();
        // 有冲突时自动落在「代理与分发」页签并展示三选一裁决卡片
        expect(find.textContaining('冲突拦截'), findsOneWidget);
        expect(find.text('保留本地'), findsOneWidget);
        expect(find.text('回写中心库'), findsOneWidget);
        expect(find.text('备份后覆盖'), findsOneWidget);

        await tester.tap(find.text('保留本地'));
        await tester.pumpAndSettle();
        expect(find.textContaining('冲突拦截'), findsNothing);
      },
    );

    testWidgets(
      'Discover pre-install review enforces high-risk audit confirmation gate before enabling install',
      (tester) async {
        tester.view.physicalSize = const Size(1400, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final prefs = await demoPrefs();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const SkillsPage(
                initialMachineId: 'm-mac',
                initialTab: kSkillTabDiscover,
                managedByShell: true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 输入触发高危审计的演示仓库标识
        await tester.enterText(
          find.byKey(const ValueKey('skill_paste_input')),
          'acme/unsafe-risk-skill',
        );
        await tester.tap(find.text('解析并预检'));
        await tester.pumpAndSettle();

        expect(find.textContaining('高危安全审计拦截'), findsOneWidget);
        expect(find.textContaining('curl | bash'), findsWidgets);

        // 未勾选二次确认前，放行安装按钮必须处于禁用态
        final btnBefore = tester.widget<McpSoftActionButton>(
          find.byKey(const ValueKey('skill_confirm_install_btn')),
        );
        expect(btnBefore.onTap, isNull);

        // 勾选风险确认复选框后，按钮解锁并完成安装
        await tester.tap(find.byKey(const ValueKey('skill_high_risk_confirm')));
        await tester.pumpAndSettle();

        final btnAfter = tester.widget<McpSoftActionButton>(
          find.byKey(const ValueKey('skill_confirm_install_btn')),
        );
        expect(btnAfter.onTap, isNotNull);

        await tester.tap(find.byKey(const ValueKey('skill_confirm_install_btn')));
        await tester.pumpAndSettle();
        expect(find.textContaining('高危安全审计拦截'), findsNothing);
      },
    );

    testWidgets(
      'Mobile (<720px) enforces read-only + agent toggle + sync boundary and restricts install/delete/overwrite',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final prefs = await demoPrefs();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
            child: MaterialApp(
              theme: QingyaTheme.dark(),
              home: const SkillsPage(
                initialMachineId: 'm-linux',
                initialTab: kSkillTabLibrary,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 手机端：隐藏桌面「一键导入」与数据表，展示只读边界提示卡与同步按钮
        expect(find.byType(QingyaDesktopOnlyHintCard), findsOneWidget);
        expect(find.byType(McpDataTableCard), findsNothing);
        expect(find.text('一键导入'), findsNothing);
        expect(find.byTooltip('触发同步'), findsOneWidget);

        // 打开详情抽屉：可查看 SKILL.md 与按代理开关，但无删除按钮且冲突覆盖被限制
        await tester.tap(find.text('内网灰度发布清单'));
        await tester.pumpAndSettle();
        expect(find.byType(MarkdownBody), findsOneWidget);
        expect(find.text('删除'), findsNothing);

        await tester.tap(find.textContaining('代理与分发'));
        await tester.pumpAndSettle();
        expect(find.byType(Switch), findsWidgets);
        expect(find.text('冲突覆盖与回写请在桌面端裁决'), findsOneWidget);
        expect(find.text('备份后覆盖'), findsNothing);

        // 关闭底部抽屉，切换至「发现安装」确认展示桌面引导提示
        Navigator.of(tester.element(find.text('冲突覆盖与回写请在桌面端裁决'))).pop();
        await tester.pumpAndSettle();
        await tester.tap(find.text('发现安装'));
        await tester.pumpAndSettle();
        expect(find.text('发现与安装技能请在轻芽桌面端操作'), findsOneWidget);
        expect(find.byKey(const ValueKey('skill_paste_input')), findsNothing);
      },
    );

    testWidgets(
      'SettingsSection.skills & DeviceSkillsCard render and update skill policy controls',
      (tester) async {
        tester.view.physicalSize = const Size(1100, 860);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final prefs = await demoPrefs();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const SettingsPage(section: SettingsSection.skills),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('默认分发模式'), findsOneWidget);
        expect(find.text('启用在线公开技能市场检索'), findsOneWidget);
        expect(find.text('定期自动检测上游技能更新'), findsOneWidget);
        expect(find.text('默认拦截高危安全审计项'), findsOneWidget);

        // 验证设备详情页 DeviceSkillsCard 摘要渲染
        await tester.pumpWidget(
          ProviderScope(
            overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
            child: MaterialApp(
              theme: QingyaTheme.dark(),
              home: const Scaffold(
                body: SingleChildScrollView(
                  child: DeviceSkillsCard(
                    machine: Machine(
                      machineId: 'm-linux',
                      machineName: 'Linux-Dev',
                      platform: 'linux',
                      online: true,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('技能管理'), findsOneWidget);
        expect(find.text('管理技能 ›'), findsOneWidget);
        expect(find.textContaining('冲突 1'), findsOneWidget);

        // 切到手机窄屏验证 DevicesPage 顶栏状态条并排渲染「MCP 网关 ›」与「技能 ›」且无溢出
        tester.view.physicalSize = const Size(390, 844);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
            child: MaterialApp(
              theme: QingyaTheme.dark(),
              home: const DevicesPage(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('MCP 网关 ›'), findsOneWidget);
        expect(find.text('技能 ›'), findsOneWidget);
      },
    );

    testWidgets(
      'Multi-skill repo shows subpath picker, project scope enforces projectId, and device_local toggle emits global scope + machineId',
      (tester) async {
        tester.view.physicalSize = const Size(1400, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final prefs = await demoPrefs();
        final container = ProviderContainer(
          overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const SkillsPage(
                initialMachineId: 'm-linux',
                initialTab: kSkillTabDiscover,
                managedByShell: true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1. 粘贴多技能仓库 -> 弹出候选子路径选择器 -> 选择 skills/frontend-craft -> 二次拉取并打开预检弹窗
        await tester.enterText(
          find.byKey(const ValueKey('skill_paste_input')),
          'acme/multi-skills-repo',
        );
        await tester.tap(find.text('解析并预检'));
        await tester.pumpAndSettle();

        expect(find.text('选择仓库中的目标技能子目录'), findsOneWidget);
        expect(find.text('skills/frontend-craft'), findsOneWidget);
        expect(find.text('skills/go-concurrency-guard'), findsOneWidget);

        await tester.tap(find.text('skills/frontend-craft'));
        await tester.pumpAndSettle();
        expect(find.text('安装前安全预检 · frontend-craft'), findsOneWidget);

        // 2. 切换为「项目级」：未填 projectId 时拦截提交，填写后写入 SkillRecord.projectId 与 SkillAssignment.projectId
        await tester.tap(find.text('项目级'));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('skill_install_project_id_input')),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const ValueKey('skill_confirm_install_btn')));
        await tester.pumpAndSettle();
        // 弹窗保持打开并提示必填
        expect(find.text('安装前安全预检 · frontend-craft'), findsOneWidget);

        await tester.enterText(
          find.byKey(const ValueKey('skill_install_project_id_input')),
          'agent-status',
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('skill_confirm_install_btn')));
        await tester.pumpAndSettle();
        expect(find.text('安装前安全预检 · frontend-craft'), findsNothing);

        final installedSkill = container
            .read(skillRepositoryProvider)
            .skills
            .firstWhere((s) => s.slug == 'frontend-craft');
        expect(installedSkill.scope, kSkillScopeProject);
        expect(installedSkill.projectId, 'agent-status');
        final projAssigns = container
            .read(skillRepositoryProvider)
            .assignments
            .where((a) => a.skillId == installedSkill.id)
            .toList();
        expect(projAssigns, isNotEmpty);
        for (final a in projAssigns) {
          expect(a.scope, kSkillScopeProject);
          expect(a.projectId, 'agent-status');
        }

        // 3. 在 device_local 技能详情抽屉切换代理开关，确认分配矩阵 scope 始终为 global 且保留 machineId
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: QingyaTheme.dark(),
              home: const SkillsPage(
                initialMachineId: 'm-linux',
                initialTab: kSkillTabLibrary,
                managedByShell: true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('内网灰度发布清单'));
        await tester.pumpAndSettle();

        final firstSwitch = find.byType(Switch).first;
        await tester.tap(firstSwitch);
        await tester.pumpAndSettle();

        final localAssigns = container
            .read(skillRepositoryProvider)
            .assignments
            .where((a) => a.skillId == 'skill-internal-deploy')
            .toList();
        expect(localAssigns, isNotEmpty);
        for (final a in localAssigns) {
          expect(a.scope, kSkillScopeGlobal);
          expect(a.machineId, 'm-linux');
        }

        // 4. 在详情抽屉切换作用域至「项目级」：必须弹出逻辑项目绑定弹窗并保存 projectId
        await tester.tap(find.text('项目级').last);
        await tester.pumpAndSettle();
        expect(find.text('绑定逻辑项目 ID'), findsOneWidget);
        await tester.enterText(
          find.byKey(const ValueKey('skill_scope_project_input')),
          'corp-ops',
        );
        await tester.tap(find.text('确认绑定'));
        await tester.pumpAndSettle();

        final updatedLocal = container
            .read(skillRepositoryProvider)
            .skills
            .firstWhere((s) => s.id == 'skill-internal-deploy');
        expect(updatedLocal.scope, kSkillScopeProject);
        expect(updatedLocal.projectId, 'corp-ops');
        expect(updatedLocal.machineId, isEmpty);
      },
    );
  });
}
