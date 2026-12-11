import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:motor/motor.dart';
import 'package:qingya/app.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/pages/devices_page.dart';
import 'package:qingya/ui/pages/home_page.dart';
import 'package:qingya/ui/pages/quotas_page.dart';
import 'package:qingya/ui/pages/request_records_page.dart';
import 'package:qingya/ui/pages/sessions_page.dart';
import 'package:qingya/ui/pages/usage_page.dart';
import 'package:qingya/ui/widgets/common/dashboard_card.dart';
import 'package:qingya/ui/widgets/common/glass_surface.dart';
import 'package:qingya/ui/widgets/common/home_sprout_badge.dart';
import 'package:qingya/ui/widgets/common/interactive_stat_tiles.dart';
import 'package:qingya/ui/widgets/common/skeleton.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  Future<void> pumpMobileApp(
    WidgetTester tester, {
    Size size = const Size(390, 844),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    SharedPreferences.setMockInitialValues(const {'demo_mode': true});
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
    'Mobile main tabs share uniform single-row icon-only top bars',
    (tester) async {
      await pumpMobileApp(tester);

      Finder headerOf(Type pageType) => find.descendant(
            of: find.byType(pageType),
            matching: find.byType(QingyaGlassHeader),
          );

      List<QingyaHeaderIconButton> iconButtonsIn(Finder headerFinder) => tester
          .widgetList<QingyaHeaderIconButton>(
            find.descendant(
              of: headerFinder,
              matching: find.byType(QingyaHeaderIconButton),
            ),
          )
          .toList();

      // 1. 总览：标题旁附轻量嫩芽徽章 + 右侧订阅额度、搜索、设置（3 个纯图标，无刷新、无胶囊）
      final homeHeader = headerOf(HomePage);
      final homeWidget = tester.widget<QingyaGlassHeader>(homeHeader);
      final homeHeight = tester.getSize(homeHeader).height;
      expect(homeWidget.bottom, isNull);
      expect(homeWidget.titleTrailing, isA<HomeSproutHeaderBadge>());
      expect(
        find.descendant(
          of: homeHeader,
          matching: find.byType(QingyaHeaderActionPill),
        ),
        findsNothing,
      );
      expect(
        iconButtonsIn(homeHeader).map((b) => b.tooltip).toList(),
        ['订阅额度', '搜索', '设置'],
      );

      // 2. 会话：历史会话、设置（2 个纯图标，等高）
      await tester.tap(find.text('会话'));
      await tester.pumpAndSettle();
      final sessionsHeader = headerOf(SessionsPage);
      final sessionsWidget = tester.widget<QingyaGlassHeader>(sessionsHeader);
      expect(sessionsWidget.bottom, isNull);
      expect(sessionsWidget.titleTrailing, isNull);
      expect(tester.getSize(sessionsHeader).height, equals(homeHeight));
      expect(
        find.descendant(
          of: sessionsHeader,
          matching: find.byType(QingyaHeaderActionPill),
        ),
        findsNothing,
      );
      expect(
        iconButtonsIn(sessionsHeader).map((b) => b.tooltip).toList(),
        ['历史会话', '设置'],
      );

      // 3. 设备：添加设备、设置（2 个纯图标，不高亮、无标题旁胶囊、等高）
      await tester.tap(find.text('设备'));
      await tester.pumpAndSettle();
      final devicesHeader = headerOf(DevicesPage);
      final devicesWidget = tester.widget<QingyaGlassHeader>(devicesHeader);
      expect(devicesWidget.bottom, isNull);
      expect(devicesWidget.titleTrailing, isNull);
      expect(tester.getSize(devicesHeader).height, equals(homeHeight));
      final deviceBtns = iconButtonsIn(devicesHeader);
      expect(deviceBtns.map((b) => b.tooltip).toList(), ['添加设备', '设置']);
      expect(deviceBtns.any((b) => b.highlighted), isFalse);

      // 4. 用量：订阅额度、调用记录、设置（3 个纯图标，单行等高，筛选与时间条下沉到内容区）
      await tester.tap(find.text('用量'));
      await tester.pumpAndSettle();
      final usageHeader = headerOf(UsagePage);
      final usageWidget = tester.widget<QingyaGlassHeader>(usageHeader);
      expect(usageWidget.bottom, isNull);
      expect(usageWidget.titleTrailing, isNull);
      expect(tester.getSize(usageHeader).height, equals(homeHeight));
      expect(
        find.descendant(
          of: usageHeader,
          matching: find.byType(QingyaHeaderActionPill),
        ),
        findsNothing,
      );
      expect(
        iconButtonsIn(usageHeader).map((b) => b.tooltip).toList(),
        ['订阅额度', '调用记录', '设置'],
      );
      // 筛选按钮在用量页内容区，不在顶栏中
      expect(
        find.descendant(
          of: find.byType(UsagePage),
          matching: find.byTooltip('筛选'),
        ),
        findsOneWidget,
      );

      // 5. 二级子页：订阅额度、调用记录、历史会话均无刷新按钮、单行等高、无标题旁附属物
      await tester.tap(
        find.descendant(of: usageHeader, matching: find.byTooltip('订阅额度')),
      );
      await tester.pumpAndSettle();
      final quotasHeader = headerOf(QuotasPage);
      expect(tester.widget<QingyaGlassHeader>(quotasHeader).bottom, isNull);
      expect(tester.getSize(quotasHeader).height, equals(homeHeight));
      expect(
        iconButtonsIn(quotasHeader).map((b) => b.tooltip).toList(),
        ['返回', '显示配置'],
      );
      await tester.tap(find.byTooltip('返回').last);
      await tester.pumpAndSettle();

      await tester.tap(
        find.descendant(of: usageHeader, matching: find.byTooltip('调用记录')),
      );
      await tester.pumpAndSettle();
      final recordsHeader = headerOf(RequestRecordsPage);
      final recordsWidget = tester.widget<QingyaGlassHeader>(recordsHeader);
      expect(recordsWidget.bottom, isNull);
      expect(recordsWidget.titleTrailing, isNull);
      expect(tester.getSize(recordsHeader).height, equals(homeHeight));
      expect(
        iconButtonsIn(recordsHeader).map((b) => b.tooltip).toList(),
        ['返回'],
      );
      await tester.tap(find.byTooltip('返回').last);
      await tester.pumpAndSettle();

      await tester.tap(find.text('会话'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(of: sessionsHeader, matching: find.byTooltip('历史会话')),
      );
      await tester.pumpAndSettle();
      final historyHeader = headerOf(SessionHistoryListPage);
      final historyWidget = tester.widget<QingyaGlassHeader>(historyHeader);
      expect(historyWidget.bottom, isNull);
      expect(historyWidget.titleTrailing, isNull);
      expect(tester.getSize(historyHeader).height, equals(homeHeight));
      expect(
        iconButtonsIn(historyHeader).map((b) => b.tooltip).toList(),
        ['返回实时会话'],
      );
    },
  );

  testWidgets(
    'Desktop layout preserves refresh buttons and action pills',
    (tester) async {
      await pumpMobileApp(tester, size: const Size(1280, 800));

      final homeHeader = find.descendant(
        of: find.byType(HomePage),
        matching: find.byType(QingyaGlassHeader),
      );
      expect(
        find.descendant(of: homeHeader, matching: find.byTooltip('刷新')),
        findsOneWidget,
      );

      // 桌面顶栏最右侧全局固定显示深浅主题切换按钮，跨页坐标完全一致且一键切换深浅主题
      final initialToggle = find.descendant(
        of: homeHeader,
        matching: find.byTooltip('切换深色外观'),
      );
      final isLightInitially = initialToggle.evaluate().isNotEmpty;
      final toggleOnHome = isLightInitially
          ? initialToggle
          : find.descendant(
              of: homeHeader,
              matching: find.byTooltip('切换浅色外观'),
            );
      expect(toggleOnHome, findsOneWidget);
      final homeToggleCenter = tester.getCenter(toggleOnHome);

      // 切换到「用量」与「会话」页，验证主题按钮在所有页面都固定在完全相同的全局右上角坐标
      await tester.tap(find.text('用量'));
      await tester.pumpAndSettle();
      final usageHeader = find.descendant(
        of: find.byType(UsagePage),
        matching: find.byType(QingyaGlassHeader),
      );
      final toggleOnUsage = find.descendant(
        of: usageHeader,
        matching: find.byTooltip(isLightInitially ? '切换深色外观' : '切换浅色外观'),
      );
      expect(toggleOnUsage, findsOneWidget);
      final usageToggleCenter = tester.getCenter(toggleOnUsage);
      expect(usageToggleCenter.dx, closeTo(homeToggleCenter.dx, 0.5));
      expect(usageToggleCenter.dy, closeTo(homeToggleCenter.dy, 0.5));

      await tester.tap(find.text('会话'));
      // 桌面会话页含持续流动光学动效，先完成页签转场再按帧推进而非 pumpAndSettle
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 420));
      final sessionsHeader = find.descendant(
        of: find.byType(SessionsPage),
        matching: find.byType(QingyaGlassHeader),
      );
      final toggleOnSessions = find.descendant(
        of: sessionsHeader,
        matching: find.byTooltip(isLightInitially ? '切换深色外观' : '切换浅色外观'),
      );
      expect(toggleOnSessions, findsOneWidget);
      final sessionsToggleCenter = tester.getCenter(toggleOnSessions);
      expect(sessionsToggleCenter.dx, closeTo(homeToggleCenter.dx, 0.5));
      expect(sessionsToggleCenter.dy, closeTo(homeToggleCenter.dy, 0.5));

      // 点击切换主题，提示文案与实际外观亮度立即翻转
      await tester.tap(toggleOnSessions);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final flippedTooltip = isLightInitially ? '切换浅色外观' : '切换深色外观';
      expect(
        find.descendant(
          of: sessionsHeader,
          matching: find.byTooltip(flippedTooltip),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'Skeletons, gliding SegmentedToggle, and transparent system status bar work cleanly',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var selected = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.dark(),
          home: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: StatefulBuilder(
                builder: (context, setState) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SegmentedToggle<int>(
                        compact: true,
                        value: selected,
                        options: const [(0, '今天'), (1, '7天'), (2, '30天')],
                        onChanged: (v) => setState(() => selected = v),
                      ),
                      const SizedBox(height: 14),
                      const ChartSurface(
                        height: 140,
                        isLoading: true,
                        child: SizedBox.shrink(),
                      ),
                      const SizedBox(height: 14),
                      const QingyaUsageSkeleton(),
                      const SizedBox(height: 14),
                      const QingyaQuotasSkeleton(),
                      const SizedBox(height: 14),
                      const QingyaListSkeleton(
                        itemCount: 2,
                        showMetricsStrip: true,
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(QingyaShimmer), findsWidgets);
      expect(find.byType(MotionBuilder<Offset>), findsOneWidget);

      await tester.tap(find.text('30天'));
      await tester.pump(const Duration(milliseconds: 250));
      expect(selected, 2);

      // 校验 App 层透明沉浸式状态栏配置
      await pumpMobileApp(tester);
      final region = tester.widget<AnnotatedRegion<SystemUiOverlayStyle>>(
        find.byType(AnnotatedRegion<SystemUiOverlayStyle>).first,
      );
      expect(region.value.statusBarColor, Colors.transparent);
      expect(region.value.systemNavigationBarColor, Colors.transparent);
    },
  );
}
