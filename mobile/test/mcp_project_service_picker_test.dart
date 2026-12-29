import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/mcp_repository.dart';
import 'package:qingya/domain/mcp_models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/widgets/mcp/mcp_projects_tab.dart';
import 'package:qingya/ui/widgets/workspace/workspace_master_detail.dart';
import 'package:shared_preferences/shared_preferences.dart';

MCPUpstreamTemplate _stdio(String id) => MCPUpstreamTemplate(
      id: id,
      transport: 'stdio',
      command: '$id-mcp',
    );

void main() {
  testWidgets('项目页可从已有服务复制专属服务，复制后 scope 归属该项目', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    SharedPreferences.setMockInitialValues(const {'demo_mode': true});
    final prefs = await SharedPreferences.getInstance();

    final state = McpGatewayState(
      config: MCPConfigSnapshot(
        upstreams: [
          _stdio('fast-context'),
          MCPUpstreamTemplate(
            id: 'context7',
            transport: 'http',
            url: 'http://127.0.0.1:18765/mcp',
          ),
        ],
        projects: const [MCPProject(id: 'qinya', name: '轻芽')],
      ),
      machineDetails: {
        'ynlea': MCPMachineDetailResponse(
          machineId: 'ynlea',
          machineName: 'ynlea',
          override: MCPDeviceOverride(
            machineId: 'ynlea',
            localUpstreams: [_stdio('codegraph')],
          ),
        ),
      },
    );

    final container = ProviderContainer(
      overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
    );
    addTearDown(container.dispose);
    final repo = container.read(mcpGatewayRepositoryProvider.notifier);
    // 注入带 qinya 项目的网关配置，便于校验复制后的落库结果。
    repo.state = state;

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: QingyaTheme.light(),
          home: Scaffold(
            body: McpProjectsTab(state: state),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // 桌面主从双栏默认选中首个项目，切到「MCP管理」页签后点击「添加专属服务」
    expect(find.byType(WorkspaceMasterDetailShell), findsOneWidget);
    await tester.tap(find.textContaining('关联 MCP'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加专属服务'));
    await tester.pumpAndSettle();

    // 面板列出全局与本机已有服务，并标注来源。
    expect(find.text('添加专属服务 · 轻芽'), findsOneWidget);
    expect(find.text('fast-context'), findsOneWidget);
    expect(find.text('codegraph'), findsOneWidget);
    expect(find.textContaining('全局共享'), findsWidgets);
    expect(find.textContaining('本机专属 · ynlea'), findsWidgets);
    expect(find.text('添加选中'), findsOneWidget);

    // 勾选本机服务 codegraph 后，按钮显示已选数量。
    final localRow = find.ancestor(
      of: find.text('codegraph'),
      matching: find.byType(InkWell),
    );
    await tester.tap(find.descendant(of: localRow, matching: find.byType(Checkbox)));
    await tester.pumpAndSettle();
    expect(find.text('添加选中（1）'), findsOneWidget);

    await tester.tap(find.text('添加选中（1）'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('添加专属服务 · 轻芽'), findsNothing);

    final project =
        repo.state.config!.projects.firstWhere((p) => p.id == 'qinya');
    expect(project.upstreams.map((u) => u.id), contains('codegraph'));
    expect(project.upstreams.single.scope, 'qinya');
  });

  testWidgets('已挂载的服务在面板里标记为已添加且不可再选', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    SharedPreferences.setMockInitialValues(const {'demo_mode': true});
    final prefs = await SharedPreferences.getInstance();

    final state = McpGatewayState(
      config: MCPConfigSnapshot(
        upstreams: [_stdio('fast-context')],
        projects: [
          MCPProject(
            id: 'qinya',
            name: '轻芽',
            upstreams: [_stdio('fast-context').copyWith(scope: 'qinya')],
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
        child: MaterialApp(
          theme: QingyaTheme.light(),
          home: Scaffold(
            body: McpProjectsTab(state: state),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(WorkspaceMasterDetailShell), findsOneWidget);
    await tester.tap(find.textContaining('关联 MCP'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加专属服务'));
    await tester.pumpAndSettle();

    expect(find.text('已添加'), findsOneWidget);
    expect(find.text('添加选中'), findsOneWidget);
  });
}
