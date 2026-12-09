import 'package:flutter/material.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/domain/mcp_models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/widgets/common/desktop_only_hint_card.dart';
import 'package:qingya/ui/widgets/common/header_device_menu.dart';
import 'package:qingya/ui/widgets/common/qingya_markdown_view.dart';
import 'package:qingya/ui/widgets/mcp/mcp_common_widgets.dart';

void main() {
  Widget wrapTheme(Widget child, {required ThemeData theme}) {
    return MaterialApp(
      theme: theme,
      home: Scaffold(
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: child,
        ),
      ),
    );
  }

  final themes = <(String, ThemeData Function())>[
    ('light', QingyaTheme.light),
    ('dark', QingyaTheme.dark),
  ];

  group('QingyaHeaderDeviceMenu & QingyaDeviceSelectorStrip', () {
    const sampleItems = <QingyaHeaderDeviceItem>[
      QingyaHeaderDeviceItem(
        id: 'm-mac',
        name: 'MacBook Pro',
        subtitle: '已同步 · 12 技能',
        suffix: ':19190',
        online: true,
        hasBadge: false,
      ),
      QingyaHeaderDeviceItem(
        id: 'm-linux',
        name: 'Linux-Dev',
        subtitle: '待同步 · 2 冲突',
        suffix: ':19191',
        online: true,
        hasBadge: true,
      ),
      QingyaHeaderDeviceItem(
        id: 'm-offline',
        name: 'Home-NAS',
        subtitle: '离线',
        online: false,
      ),
    ];

    for (final (modeName, buildTheme) in themes) {
      testWidgets(
        'renders selected device, suffix, dropdown menu & selection in $modeName theme',
        (tester) async {
          String? picked;
          await tester.pumpWidget(
            wrapTheme(
              QingyaHeaderDeviceMenu(
                items: sampleItems,
                selectedId: 'm-mac',
                onSelect: (id) => picked = id,
              ),
              theme: buildTheme(),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);

          expect(find.text('MacBook Pro'), findsOneWidget);
          expect(find.text(':19190'), findsOneWidget);

          // 打开下拉菜单，验证所有设备名称、副标题与当前选中勾选图标
          await tester.tap(find.byType(QingyaHeaderDeviceMenu));
          await tester.pumpAndSettle();

          expect(find.text('已同步 · 12 技能'), findsOneWidget);
          expect(find.text('待同步 · 2 冲突'), findsOneWidget);
          expect(find.text('离线'), findsOneWidget);
          expect(find.byIcon(Icons.check_rounded), findsOneWidget);

          await tester.tap(find.text('Linux-Dev').last);
          await tester.pumpAndSettle();
          expect(picked, 'm-linux');
        },
      );

      testWidgets(
        'supports compact mode, custom builders & empty/fallback cases in $modeName theme',
        (tester) async {
          await tester.pumpWidget(
            wrapTheme(
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  QingyaHeaderDeviceMenu(
                    items: sampleItems,
                    selectedId: 'm-mac',
                    compact: true,
                    onSelect: (_) {},
                  ),
                  const SizedBox(height: 12),
                  QingyaHeaderDeviceMenu(
                    items: sampleItems,
                    selectedId: 'missing-id',
                    suffixBuilder: (item) => '[${item.id}]',
                    subtitleBuilder: (item) => '自定义:${item.name}',
                    statusColorBuilder: (c, item) =>
                        item.online ? c.primary : c.confirm,
                    onSelect: (_) {},
                  ),
                  const SizedBox(height: 12),
                  QingyaHeaderDeviceMenu(
                    items: const [],
                    selectedId: 'none',
                    onSelect: (_) {},
                  ),
                ],
              ),
              theme: buildTheme(),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);

          // compact 模式隐藏 :19190 后缀，第二个菜单回退到首项并渲染自定义 suffixBuilder
          expect(find.text(':19190'), findsNothing);
          expect(find.text('[m-mac]'), findsOneWidget);

          await tester.tap(find.text('[m-mac]'));
          await tester.pumpAndSettle();
          expect(find.text('自定义:MacBook Pro'), findsOneWidget);
          expect(find.text('自定义:Linux-Dev'), findsOneWidget);
        },
      );

      testWidgets(
        'QingyaDeviceSelectorStrip switches devices and renders badges in $modeName theme',
        (tester) async {
          String? picked;
          await tester.pumpWidget(
            wrapTheme(
              QingyaDeviceSelectorStrip(
                items: sampleItems,
                selectedId: 'm-mac',
                onSelect: (id) => picked = id,
              ),
              theme: buildTheme(),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);

          expect(find.text('MacBook Pro'), findsOneWidget);
          expect(find.text('Linux-Dev'), findsOneWidget);
          expect(find.text('Home-NAS'), findsOneWidget);

          await tester.tap(find.text('Linux-Dev'));
          await tester.pumpAndSettle();
          expect(picked, 'm-linux');
        },
      );
    }

    testWidgets(
      'McpHeaderDeviceMenu & McpDeviceSelectorStrip thin wrappers preserve MCP contract',
      (tester) async {
        const m1 = MCPMachineOverviewItem(
          machineId: 'm-1',
          machineName: 'Workstation',
          online: true,
          summary: MCPMachineSummary(
            state: kMCPGatewayStateRunning,
            listenAddr: '127.0.0.1:19190',
            pendingSyncSessions: 0,
          ),
        );
        const m2 = MCPMachineOverviewItem(
          machineId: 'm-2',
          machineName: 'Backup-Box',
          online: false,
          summary: MCPMachineSummary(
            state: kMCPGatewayStateDisabled,
            pendingSyncSessions: 2,
          ),
        );

        String? headerSelected;
        String? stripSelected;

        await tester.pumpWidget(
          wrapTheme(
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                McpHeaderDeviceMenu(
                  machines: const [m1, m2],
                  selectedMachine: m1,
                  onSelect: (id) => headerSelected = id,
                ),
                const SizedBox(height: 12),
                McpDeviceSelectorStrip(
                  machines: const [m1, m2],
                  selectedMachineId: 'm-1',
                  onSelect: (id) => stripSelected = id,
                ),
              ],
            ),
            theme: QingyaTheme.dark(),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(McpHeaderDeviceMenu), findsOneWidget);
        expect(find.byType(QingyaHeaderDeviceMenu), findsOneWidget);
        expect(find.byType(McpDeviceSelectorStrip), findsOneWidget);
        expect(find.byType(QingyaDeviceSelectorStrip), findsOneWidget);
        expect(find.text(':19190'), findsOneWidget);

        await tester.tap(find.byType(McpHeaderDeviceMenu));
        await tester.pumpAndSettle();
        expect(find.text('离线'), findsOneWidget);
        await tester.tap(find.text('Backup-Box').last);
        await tester.pumpAndSettle();
        expect(headerSelected, 'm-2');

        await tester.tap(
          find.descendant(
            of: find.byType(McpDeviceSelectorStrip),
            matching: find.text('Backup-Box'),
          ),
        );
        await tester.pumpAndSettle();
        expect(stripSelected, 'm-2');
      },
    );
  });

  group('QingyaMarkdownView', () {
    const sampleSkillMd = '''
---
name: git-hygiene
description: Keep commits clean
---

# Git Hygiene

Use `git status` before committing.

> Fail-closed conflict guard enabled.

```bash
git diff --stat
```

| Field | Value |
| --- | --- |
| Scope | Global |
''';

    for (final (modeName, buildTheme) in themes) {
      testWidgets(
        'renders Markdown and toggles to raw source in $modeName theme',
        (tester) async {
          bool? toggledMode;
          await tester.pumpWidget(
            wrapTheme(
              QingyaMarkdownView(
                data: sampleSkillMd,
                selectable: true,
                showSourceToggle: true,
                onSourceModeChanged: (v) => toggledMode = v,
              ),
              theme: buildTheme(),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);

          // 默认展示渲染后的 MarkdownBody 且可划选
          final mdFinder = find.byType(MarkdownBody);
          expect(mdFinder, findsOneWidget);
          final mdWidget = tester.widget<MarkdownBody>(mdFinder);
          expect(mdWidget.selectable, isTrue);
          expect(find.text('预览'), findsOneWidget);
          expect(find.text('源码'), findsOneWidget);
          expect(find.text('Git Hygiene'), findsOneWidget);

          // 切换至源码模式
          await tester.tap(find.text('源码'));
          await tester.pumpAndSettle();
          expect(toggledMode, isTrue);
          expect(find.byType(MarkdownBody), findsNothing);
          expect(find.byType(SelectableText), findsOneWidget);
          expect(find.textContaining('# Git Hygiene'), findsOneWidget);
          expect(find.textContaining('name: git-hygiene'), findsOneWidget);

          // 切回预览模式
          await tester.tap(find.text('预览'));
          await tester.pumpAndSettle();
          expect(toggledMode, isFalse);
          expect(find.byType(MarkdownBody), findsOneWidget);
        },
      );

      testWidgets(
        'supports controlled showSource, non-selectable mode & emptyPlaceholder in $modeName theme',
        (tester) async {
          await tester.pumpWidget(
            wrapTheme(
              const Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  QingyaMarkdownView(
                    data: '# Raw Only',
                    selectable: false,
                    showSource: true,
                    compact: true,
                  ),
                  SizedBox(height: 12),
                  QingyaMarkdownView(
                    data: '   ',
                    emptyPlaceholder: '暂无技能说明',
                  ),
                ],
              ),
              theme: buildTheme(),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);

          expect(find.byType(MarkdownBody), findsNothing);
          expect(find.byType(SelectableText), findsNothing);
          expect(find.text('# Raw Only'), findsOneWidget);
          expect(find.text('暂无技能说明'), findsOneWidget);
        },
      );
    }

    test('buildQingyaMarkdownStyleSheet reflects light/dark palette and compact sizes',
        () {
      final lightPalette = QingyaTheme.light().extension<QingyaPalette>()!;
      final darkPalette = QingyaTheme.dark().extension<QingyaPalette>()!;

      final lightSheet = buildQingyaMarkdownStyleSheet(lightPalette);
      final darkCompactSheet =
          buildQingyaMarkdownStyleSheet(darkPalette, compact: true);

      expect(lightSheet.p?.color, lightPalette.textPrimary);
      expect(lightSheet.p?.fontSize, 14);
      expect(lightSheet.code?.fontFamily, kQingyaMonoFont);
      expect(lightSheet.code?.backgroundColor, lightPalette.primarySoft);

      expect(darkCompactSheet.p?.color, darkPalette.textPrimary);
      expect(darkCompactSheet.p?.fontSize, 13);
      expect(darkCompactSheet.h1?.fontSize, 16);
      expect(darkCompactSheet.a?.color, darkPalette.primary);
    });
  });

  group('QingyaDesktopOnlyHintCard & McpDesktopOnlyHintCard', () {
    for (final (modeName, buildTheme) in themes) {
      testWidgets(
        'renders customizable title, message, icon & compact layout in $modeName theme',
        (tester) async {
          final theme = buildTheme();
          final palette = theme.extension<QingyaPalette>()!;

          await tester.pumpWidget(
            wrapTheme(
              const Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  QingyaDesktopOnlyHintCard(
                    title: '技能安装请在桌面端操作',
                    message: '手机端支持只读浏览 SKILL.md、按代理启停与触发同步。',
                  ),
                  SizedBox(height: 12),
                  QingyaDesktopOnlyHintCard(
                    title: '仅桌面端可用',
                    compact: true,
                    icon: Icons.desktop_windows_rounded,
                  ),
                  SizedBox(height: 12),
                  McpDesktopOnlyHintCard(
                    compact: true,
                    title: '手机端为快捷控台',
                    subtitle: '新增服务请在桌面端完成。',
                  ),
                ],
              ),
              theme: theme,
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);

          expect(find.text('技能安装请在桌面端操作'), findsOneWidget);
          expect(
            find.text('手机端支持只读浏览 SKILL.md、按代理启停与触发同步。'),
            findsOneWidget,
          );
          expect(find.text('仅桌面端可用'), findsOneWidget);
          expect(find.byIcon(Icons.laptop_mac_rounded), findsNWidgets(2));
          expect(find.byIcon(Icons.desktop_windows_rounded), findsOneWidget);

          // 验证 McpDesktopOnlyHintCard 委托至 QingyaDesktopOnlyHintCard
          expect(find.byType(McpDesktopOnlyHintCard), findsOneWidget);
          expect(find.byType(QingyaDesktopOnlyHintCard), findsNWidgets(3));
          expect(find.text('手机端为快捷控台'), findsOneWidget);
          expect(find.text('新增服务请在桌面端完成。'), findsOneWidget);

          // 验证卡片圆角与轻芽色板一致
          final container = tester.widget<Container>(
            find
                .descendant(
                  of: find.byType(QingyaDesktopOnlyHintCard).first,
                  matching: find.byType(Container),
                )
                .first,
          );
          final deco = container.decoration! as BoxDecoration;
          expect(deco.borderRadius, BorderRadius.circular(QingyaRadius.md));
          expect(
            deco.color,
            palette.surfaceSubtle.withValues(
              alpha: palette.isDark ? 0.65 : 0.85,
            ),
          );
        },
      );
    }
  });
}
