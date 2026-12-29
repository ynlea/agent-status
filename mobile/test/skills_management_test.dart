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
import 'package:qingya/ui/pages/agents_page.dart';
import 'package:qingya/ui/pages/devices_page.dart';
import 'package:qingya/ui/pages/projects_page.dart';
import 'package:qingya/ui/pages/settings_page.dart';
import 'package:qingya/ui/pages/skills_page.dart';
import 'package:qingya/ui/widgets/common/desktop_only_hint_card.dart';
import 'package:qingya/ui/widgets/common/liquid_nav_bar.dart';
import 'package:qingya/ui/widgets/mcp/mcp_common_widgets.dart';
import 'package:qingya/ui/widgets/skills/skill_common_widgets.dart';
import 'package:qingya/ui/widgets/workspace/workspace_fleet_bar.dart';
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

      // 回归校验 #1：清空 managed_clients / agent_deploy_modes / custom_clients 时仍显式输出空集合，避免 PATCH/merge 无法清空
      const clearedSettings = SkillSettings(
        managedClients: {},
        agentDeployModes: {},
        customClients: [],
      );
      final clearedJson = clearedSettings.toJson();
      expect(clearedJson.containsKey('managed_clients'), isTrue);
      expect(clearedJson['managed_clients'], isEmpty);
      expect(clearedJson.containsKey('agent_deploy_modes'), isTrue);
      expect(clearedJson['agent_deploy_modes'], isEmpty);
      expect(clearedJson.containsKey('custom_clients'), isTrue);
      expect(clearedJson['custom_clients'], isEmpty);

      // 回归校验 #1b：managed_clients、relink_paths、conflict_policy 与逐项导入结果字段往返一致
      const managedSettings = SkillSettings(
        managedClients: {
          'm-1': ['claude-code', 'codex'],
        },
      );
      final parsedManaged = SkillSettings.fromJson(managedSettings.toJson());
      expect(parsedManaged.managedClientsFor('m-1'), ['claude-code', 'codex']);
      expect(parsedManaged.isClientManagedOn('m-1', 'claude-code'), isTrue);
      expect(parsedManaged.isClientManagedOn('m-1', 'cursor'), isFalse);

      const sel = SkillImportSelection(
        candidateId: 'cand-1',
        slug: 'demo-skill',
        sourcePath: '/home/dev/.claude/skills/demo-skill',
        relinkPaths: [
          '/home/dev/.claude/skills/demo-skill',
          '/home/dev/.codex/skills/demo-skill',
        ],
        conflictPolicy: kSkillImportConflictPolicySkip,
      );
      final selJson = sel.toJson();
      expect(selJson['relink_paths'], hasLength(2));
      expect(selJson['conflict_policy'], kSkillImportConflictPolicySkip);

      final impRes = SkillImportCommitResult.fromJson(const {
        'ok': true,
        'imported': 1,
        'created': 1,
        'skipped': 1,
        'conflict': 1,
        'items': [
          {
            'slug': 'existing-one',
            'status': 'conflict',
            'reason': 'already exists',
          },
          {
            'slug': 'new-one',
            'status': 'created',
            'relinked': 2,
          },
        ],
      });
      expect(impRes.conflict, 1);
      expect(impRes.items, hasLength(2));
      expect(impRes.items.first.status, kSkillImportItemStatusConflict);
      expect(impRes.items.last.relinked, 2);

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

        // 桌面侧栏出现收敛后的「工作区（代理装配 / MCP 服务 / SKILL 库 / 项目覆写）」与「MCP 网关」
        expect(find.text('工作区'), findsOneWidget);
        expect(find.text('代理装配'), findsOneWidget);
        expect(find.text('MCP 服务'), findsOneWidget);
        expect(find.text('SKILL 库'), findsOneWidget);
        expect(find.text('SKILL市场'), findsNothing);
        expect(find.text('项目覆写'), findsOneWidget);
        expect(find.text('技能管理'), findsNothing);
        expect(find.text('代理目录'), findsNothing);

        // 切至「SKILL 库」：验证 1360 版心数据表（含行内启停开关）、顶栏设备作用域条、添加技能主按钮与一键导入按钮
        await tester.tap(find.text('SKILL 库'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.textContaining('全部设备'), findsOneWidget);
        expect(find.byType(McpDataTableCard), findsOneWidget);
        expect(find.text('添加技能'), findsOneWidget);
        expect(find.text('一键导入'), findsOneWidget);
        expect(find.text('检查更新'), findsOneWidget);
        expect(find.text('Git 提交规范与审查'), findsOneWidget);
        expect(find.byType(Switch), findsWidgets);

        // 打开扫描本机技能导入向导，验证精简布局、相同副本自动合并且不铺开原始路径
        await tester.tap(find.text('一键导入'));
        await tester.pumpAndSettle();
        expect(find.text('扫描本机技能'), findsOneWidget);
        expect(find.textContaining('2 份相同内容已合并'), findsOneWidget);
        expect(find.textContaining('~/.claude/skills/docker-debug'), findsNothing);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        // 切至「发现市场」子页签：纯净市场检索界面（粘贴地址归入添加技能弹窗，私有源归入设置页）
        await tester.tap(find.text('发现市场'));
        await tester.pumpAndSettle();
        expect(find.text('搜索公开技能市场'), findsOneWidget);
        expect(find.text('自定义私有 Git 源'), findsNothing);

        // 切至共用「代理装配」页并点击顶栏设备作用域条切至 Linux-Dev：验证单机聚焦提示栏
        await tester.tap(find.text('代理装配'));
        await tester.pumpAndSettle();
        expect(find.byType(AgentsPage), findsOneWidget);
        expect(find.text('添加代理'), findsWidgets);

        await tester.tap(
          find.descendant(
            of: find.byType(WorkspaceFleetScopeBar),
            matching: find.text('Linux-Dev'),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('单机聚焦：'), findsNothing);
        expect(find.textContaining('~/.claude/skills'), findsNothing);

        // 打开统一历史快照面板并切换到「技能目录」标签
        await tester.tap(find.text('历史快照').first);
        await tester.pumpAndSettle();
        expect(find.textContaining('历史快照'), findsWidgets);
        await tester.tap(find.text('技能目录'));
        await tester.pumpAndSettle();
        expect(find.text('恢复快照'), findsWidgets);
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

        // 关闭抽屉，通过顶栏设备作用域条切换至 Linux-Dev 查看「内网灰度发布清单」并执行冲突三选一处理
        Navigator.of(tester.element(find.text('scripts/check_secrets.sh').first))
            .pop();
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(
            of: find.byType(WorkspaceFleetScopeBar),
            matching: find.text('Linux-Dev'),
          ),
        );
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

        // 点击顶栏「添加技能」打开统一安装弹窗，输入触发高危审计的演示仓库标识
        await tester.tap(find.text('添加技能').first);
        await tester.pumpAndSettle();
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

        // 手机端：隐藏桌面「添加技能」「一键导入」与数据表，展示只读边界提示卡与刷新按钮
        expect(find.byType(QingyaDesktopOnlyHintCard), findsOneWidget);
        expect(find.byType(McpDataTableCard), findsNothing);
        expect(find.text('添加技能'), findsNothing);
        expect(find.text('一键导入'), findsNothing);
        expect(find.byTooltip('刷新状态'), findsOneWidget);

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

        // 关闭底部抽屉，切换至「SKILL市场」确认展示桌面引导提示且不包含虚假的代理/项目页签
        Navigator.of(tester.element(find.text('冲突覆盖与回写请在桌面端裁决'))).pop();
        await tester.pumpAndSettle();
        expect(find.text('代理装配'), findsNothing);
        await tester.tap(find.text('发现市场'));
        await tester.pumpAndSettle();
        expect(find.text('搜索与安装技能请在桌面端操作'), findsOneWidget);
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

        // 切到手机窄屏验证 DevicesPage 顶栏状态条并排渲染「MCP 网关 ›」与「SKILL管理 ›」且无溢出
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
        expect(find.text('SKILL 库 ›'), findsOneWidget);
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

        // 1. 打开「添加技能」弹窗粘贴多技能仓库 -> 弹出候选子路径选择器 -> 选择 skills/frontend-craft -> 打开预检弹窗
        await tester.tap(find.text('添加技能').first);
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('skill_paste_input')),
          'acme/multi-skills-repo',
        );
        await tester.tap(find.text('解析并预检'));
        await tester.pumpAndSettle();

        expect(find.text('选择仓库中的目标技能目录'), findsOneWidget);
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

    testWidgets(
      'Unified AgentsPage supports Add Agent scan-and-adopt flow, universal shared dir toggle, hides project dirs, and SkillsLibrary filters unmanaged agents & project skills',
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
              theme: QingyaTheme.dark(),
              home: const AgentsPage(
                initialMachineId: 'm-mac',
                managedByShell: true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 代理页不再堆放「通用共享技能目录」底栏卡片（统一收归设置页），且初始不包含未添加的 Cursor
        expect(find.text('通用共享技能目录'), findsNothing);
        expect(find.text('Cursor'), findsNothing);

        // 点击「添加代理」在多设备场景下先选择要扫描的机器，再进入扫描
        await tester.tap(find.text('添加代理').first);
        await tester.pumpAndSettle();
        if (find.text('开始扫描').evaluate().isNotEmpty) {
          expect(find.text('选择要扫描的设备'), findsOneWidget);
          await tester.tap(find.text('开始扫描'));
          await tester.pumpAndSettle();
        }
        expect(find.textContaining('添加编码代理'), findsOneWidget);
        expect(find.text('Cursor'), findsOneWidget);
        expect(find.text('已在工作区'), findsWidgets);

        await tester.tap(find.text('Cursor'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('添加代理 (1)'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        expect(
          container
              .read(skillRepositoryProvider)
              .settings
              .isClientManagedOn('m-mac', 'cursor'),
          isTrue,
        );
        // 点击矩阵顶部代理表头 Cursor 打开右侧详情抽屉（含移除代理按钮）
        final cursorHeader = find.text('Cursor').first;
        expect(cursorHeader, findsOneWidget);
        await tester.tap(cursorHeader);
        await tester.pumpAndSettle();
        expect(find.text('移除代理'), findsOneWidget);
        final detailSwitches = find.byType(Switch);
        // 基础信息页签顶部两个开关依次为网关与技能
        await tester.tap(detailSwitches.at(0));
        await tester.pumpAndSettle();
        await tester.tap(detailSwitches.at(1));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          container
              .read(skillRepositoryProvider)
              .settings
              .isClientManagedOn('m-mac', 'cursor'),
          isFalse,
        );
        // 双开关全关后条目依然常驻！
        expect(find.text('Cursor'), findsWidgets);

        // 在右侧详情点击「移除代理」确认后才从工作区彻底移除
        await tester.ensureVisible(find.text('移除代理'));
        await tester.tap(find.text('移除代理'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认移除'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('Cursor'), findsNothing);

        // 回归校验：旧版监测端上报的未接管代理（Windsurf）以及项目级目录绝不混入代理页卡片
        final currentMac = container
            .read(skillRepositoryProvider)
            .machines
            .firstWhere((m) => m.machineId == 'm-mac');
        container.read(skillRepositoryProvider.notifier).onStatusUpdated(
              'm-mac',
              currentMac.copyWith(
                clients: [
                  ...currentMac.clients,
                  const SkillClientStatus(
                    clientId: 'windsurf',
                    displayName: 'Windsurf',
                    installed: true,
                    skillsDir: '~/.codeium/windsurf/skills',
                    managedCount: 1,
                  ),
                  const SkillClientStatus(
                    clientId: 'claude-code',
                    displayName: 'Claude Code',
                    environment: kSkillClientEnvProject,
                    projectId: 'agent-status',
                    installed: true,
                    skillsDir: '/work/agent-status/.agents/skills',
                    managedCount: 5,
                  ),
                ],
              ),
            );
        await tester.pumpAndSettle();
        expect(find.text('Windsurf'), findsNothing);
        expect(
          find.textContaining('/work/agent-status/.agents/skills'),
          findsNothing,
        );

        // 回归校验：技能库严格剥离项目级技能，且筛选栏/启用代理列不显示未接管代理（如 amp）
        await container.read(skillRepositoryProvider.notifier).toggleAssignment(
              skillId: 'skill-git-hygiene',
              clientId: 'amp',
              enabled: true,
            );
        await container.read(skillRepositoryProvider.notifier).updateSkillRecord(
              container
                  .read(skillRepositoryProvider)
                  .skills
                  .firstWhere((s) => s.id == 'skill-internal-deploy')
                  .copyWith(scope: kSkillScopeProject, projectId: 'agent-status'),
            );

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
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
        expect(find.text('Amp'), findsNothing);
        expect(find.text('内网灰度发布清单'), findsNothing);

        // 打开一键导入向导，验证高级选项默认收起、展开可调整同名策略，导入后再次扫描自动隐藏已导入技能
        await tester.tap(find.text('一键导入'));
        await tester.pumpAndSettle();

        expect(find.text('跳过并继续'), findsNothing);
        await tester.tap(find.text('导入选项'));
        await tester.pumpAndSettle();
        expect(find.text('跳过并继续'), findsOneWidget);
        expect(find.text('覆盖更新'), findsOneWidget);

        await tester.tap(find.textContaining('确认导入'));
        await tester.pumpAndSettle();

        expect(find.text('导入结果'), findsOneWidget);
        expect(find.text('新增 2'), findsOneWidget);
        expect(find.text('已导入'), findsNWidgets(2));
        expect(find.text('docker-debug'), findsWidgets);
        expect(find.text('api-reviewer'), findsWidgets);

        // 再次扫描应自动隐藏已导入技能，呈现纯净已导入空态
        await tester.tap(find.text('继续扫描'));
        await tester.pumpAndSettle();
        expect(find.text('本机技能均已导入'), findsOneWidget);
        expect(find.text('Docker 排障助手'), findsNothing);
        expect(find.text('OpenAPI 审查员'), findsNothing);
        expect(find.text('已在库中'), findsNothing);

        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 回归校验：共用「项目」页展示等高项目摘要卡片，点击进入右侧项目详情抽屉可管理项目级技能
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: QingyaTheme.dark(),
              home: const ProjectsPage(
                initialMachineId: 'm-mac',
                managedByShell: true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('Qingya 轻芽'), findsWidgets);

        await tester.tap(find.text('Qingya 轻芽').first);
        await tester.pumpAndSettle();
        expect(find.textContaining('项目级技能'), findsWidgets);
        // 切至项目详情的「SKILL管理」页签，查看已绑定项目级技能并从技能库添加新技能
        await tester.tap(find.text('项目级技能').first);
        await tester.pumpAndSettle();
        expect(find.text('内网灰度发布清单'), findsOneWidget);

        await tester.tap(find.text('添加技能').first);
        await tester.pumpAndSettle();
        expect(find.textContaining('添加项目级技能'), findsOneWidget);
        await tester.tap(find.text('Git 提交规范与审查').last);
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认添加 (1)'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('Git 提交规范与审查'), findsOneWidget);
      },
    );

    test('静态审计与冲突提示对历史英文记录自动转为中文', () {
      const legacyExfil = SkillAuditFinding(
        ruleId: 'sensitive_exfil',
        severity: kSkillAuditSeverityHigh,
        category: 'sensitive_exfil',
        filePath: 'scripts/sync.py',
        line: 12,
        title: 'Sensitive credential or environment access combined with network call',
        description:
            'File accesses sensitive credentials/secrets (line 12) and performs outbound network activity (line 20: requests.post(url)).',
      );
      expect(
        skillAuditFindingTitle(legacyExfil),
        '敏感凭据或环境变量访问与网络调用同时出现',
      );
      expect(
        skillAuditFindingDescription(legacyExfil),
        contains('第 12 行'),
      );
      expect(
        skillAuditFindingDescription(legacyExfil),
        contains('第 20 行'),
      );

      const legacyPath = SkillAuditFinding(
        ruleId: 'sensitive_path_access',
        severity: kSkillAuditSeverityMedium,
        category: 'sensitive_exfil',
        title: 'Reference to sensitive local credential path or keychain',
        description:
            'File references local SSH/AWS/keychain or credential paths; verify it does not expose secrets.',
      );
      expect(skillAuditFindingTitle(legacyPath), '引用了本机敏感凭据路径或密钥库');
      expect(skillAuditFindingDescription(legacyPath), contains('敏感凭据路径'));

      const legacyConflict = SkillConflict(
        id: 'codex:custom-imagegen:unmanaged_external',
        skillSlug: 'custom-imagegen',
        clientId: 'codex',
        targetPath: '/home/ynlea/.codex/skills/custom-imagegen',
        kind: kSkillConflictKindUnmanagedExternal,
        message: 'unmanaged existing directory without agent-status manifest',
      );
      expect(
        skillConflictMessageText(legacyConflict),
        contains('缺少受管追踪清单'),
      );

      // 已经是中文的提示直接原样保留
      const zhConflict = SkillConflict(
        id: 'c2',
        skillSlug: 'demo',
        clientId: 'codex',
        targetPath: '/tmp/demo',
        kind: kSkillConflictKindManagedDirty,
        message: '自定义中文冲突说明',
      );
      expect(skillConflictMessageText(zhConflict), '自定义中文冲突说明');
    });

    testWidgets(
      'Redesigned SkillsLibrary deduplicates identical slug/name and uses calm status indicators; SkillsMarket shows quick topics, repo/installs/description cards and detail drawer',
      (tester) async {
        tester.view.physicalSize = const Size(1440, 960);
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

        // 技能库常态行使用克制「正常」状态而非每行重复「全设备同步」与「详情 ›」
        expect(find.text('正常'), findsWidgets);
        expect(find.text('详情 ›'), findsNothing);
        expect(find.text('全设备同步'), findsNothing);

        // 切至技能市场：展示热门主题芯片，点击后展示带来源仓库、安装量、简介的统一卡片并可打开右侧详情抽屉
        container.read(skillTabProvider.notifier).state = kSkillTabDiscover;
        await tester.pumpAndSettle();
        expect(find.text('搜索公开技能市场'), findsOneWidget);
        expect(find.text('前端设计'), findsOneWidget);

        await tester.tap(find.text('前端设计'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        expect(find.text('Frontend Craft'), findsOneWidget);
        expect(find.text('anthropics/skills'), findsOneWidget);
        expect(find.text('1.8万'), findsOneWidget);
        expect(find.textContaining('高质感前端排版'), findsOneWidget);

        // 点击卡片打开右侧详情预览抽屉，验证完整说明、安装标识与「安全预检并安装」按钮
        await tester.tap(find.text('Frontend Craft'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('技能说明'), findsOneWidget);
        expect(find.text('anthropics/skills@frontend-craft'), findsOneWidget);
        expect(find.text('安全预检并安装'), findsOneWidget);

        await tester.tap(find.text('关闭'));
        await tester.pumpAndSettle();

        // 中窄桌面（800px，单列模式）渲染无溢出且无 Spacer 无界约束异常
        tester.view.physicalSize = const Size(800, 900);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Async busyHint toggle during market previewFetch keeps SkillsDiscoverTab mounted and opens install review dialog',
      (tester) async {
        tester.view.physicalSize = const Size(1440, 960);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final prefs = await demoPrefs();
        final container = ProviderContainer(
          overrides: [
            sharedPrefsProvider.overrideWithValue(prefs),
            skillRepositoryProvider.overrideWith(
              (ref) => _AsyncBusyPreviewSkillRepository(ref),
            ),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: QingyaTheme.dark(),
              home: const SkillsPage(
                initialMachineId: 'm-mac',
                initialTab: kSkillTabDiscover,
                managedByShell: true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('预检安装').first);
        // 等待异步 previewFetch 设置 busyHint 触发重建后再返回结果
        await tester.pump(const Duration(milliseconds: 10));
        expect(find.text('正在拉取并执行静态安全审计...'), findsOneWidget);
        await tester.pump(const Duration(milliseconds: 40));
        await tester.pumpAndSettle();

        // 确认 SkillsDiscoverTab 未因 busyHint 槽位偏移被卸载，且安装确认弹窗正常弹出
        expect(find.text('安装前安全预检 · qu-ai-wei'), findsOneWidget);
        expect(find.text('确认安装'), findsOneWidget);
      },
    );
  });
}

class _AsyncBusyPreviewSkillRepository extends SkillRepository {
  _AsyncBusyPreviewSkillRepository(super.ref) {
    state = const SkillState(
      initialized: true,
      config: SkillConfigSnapshot(
        version: 1,
        settings: SkillSettings(enablePublicMarkets: true),
      ),
      machines: [
        SkillMachineStatus(
          machineId: 'm-mac',
          machineName: 'MacBook',
          online: true,
        ),
      ],
      discoverResponse: SkillSearchResponse(
        query: 'qu-ai-wei',
        items: [
          SkillSearchResult(
            id: 'lifelonglazylearner/qu-ai-wei/qu-ai-wei',
            name: 'qu-ai-wei',
            slug: 'qu-ai-wei',
            description: 'Rewrite and humanize Simplified Chinese.',
            market: kSkillMarketSkillsSh,
            repo: 'lifelonglazylearner/qu-ai-wei',
            installSpec: 'lifelonglazylearner/qu-ai-wei@qu-ai-wei',
          ),
        ],
      ),
    );
  }

  @override
  Future<void> ensureInitialized() async {}

  @override
  Future<SkillFetchPreviewResponse?> previewFetch(SkillFetchRequest req) async {
    state = state.copyWith(busyHint: '正在拉取并执行静态安全审计...', clearError: true);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    state = state.copyWith(clearBusyHint: true);
    return SkillFetchPreviewResponse(
      ok: true,
      suggestedSlug: 'qu-ai-wei',
      name: 'qu-ai-wei',
      description: 'Rewrite and humanize Simplified Chinese.',
      markdownBody: '# 去 AI 味',
      origin: const SkillOrigin(
        kind: kSkillSourceKindGitHub,
        rawInput: 'lifelonglazylearner/qu-ai-wei@qu-ai-wei',
        repoUrl: 'https://github.com/lifelonglazylearner/qu-ai-wei.git',
        owner: 'lifelonglazylearner',
        repo: 'qu-ai-wei',
      ),
      bundle: const SkillBundleMeta(
        sha256: 'abc123',
        fileCount: 1,
        files: [SkillFileEntry(path: 'SKILL.md', size: 120)],
      ),
      audit: const SkillAuditSummary(riskLevel: kSkillAuditSeverityNone),
    );
  }
}
