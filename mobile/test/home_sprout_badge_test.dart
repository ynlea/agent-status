import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/app.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/domain/sprout_growth.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/pages/home_page.dart';
import 'package:qingya/ui/pages/settings_page.dart';
import 'package:qingya/ui/widgets/common/glass_surface.dart';
import 'package:qingya/ui/widgets/common/home_sprout_badge.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  Future<void> pumpApp(
    WidgetTester tester, {
    Size size = const Size(390, 844),
    Map<String, Object> prefsValues = const {'demo_mode': true},
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    SharedPreferences.setMockInitialValues(prefsValues);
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
    'Mobile HomePage displays daily sprout badge beside title and opens growth sheet on tap',
    (tester) async {
      await pumpApp(tester);

      final badge = find.descendant(
        of: find.byType(HomePage),
        matching: find.byType(HomeSproutHeaderBadge),
      );
      expect(badge, findsOneWidget);

      await tester.tap(badge);
      await tester.pump(const Duration(milliseconds: 350));

      // 弹层应完整展示 5 档成长形态与今日统计项
      for (final stage in SproutStage.values) {
        expect(find.text(stage.labelZh), findsOneWidget);
      }
      expect(find.text('今日用量'), findsWidgets);
      expect(find.text('有效调用'), findsOneWidget);
      expect(find.text('完成会话'), findsOneWidget);
      expect(find.textContaining('次日零点自然重置'), findsOneWidget);
    },
  );

  testWidgets(
    'Mobile HomePage hides sprout badge when island_sprout_enabled is false',
    (tester) async {
      await pumpApp(
        tester,
        prefsValues: const {
          'demo_mode': true,
          'island_sprout_enabled': false,
        },
      );

      final homeHeader = find.descendant(
        of: find.byType(HomePage),
        matching: find.byType(QingyaGlassHeader),
      );
      expect(
        tester.widget<QingyaGlassHeader>(homeHeader).titleTrailing,
        isNull,
      );
      expect(find.byType(HomeSproutHeaderBadge), findsNothing);
    },
  );

  testWidgets(
    'Mobile HomeSproutHeaderBadge and growth sheet fit cleanly on 360px phone with 1.25x text scale',
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final growth = SproutGrowthState.preview(
        stage: SproutStage.bloom,
        sessionState: SessionState.confirm,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.light(),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(1.25),
            ),
            child: child!,
          ),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Column(
                children: [
                  QingyaGlassHeader(
                    title: '总览',
                    showMobileSettings: true,
                    titleTrailing: HomeSproutHeaderBadge(
                      growth: growth,
                      onTap: () => showSproutGrowthSheet(
                        ctx,
                        growth: growth,
                        doneCount: 6,
                        confirmCount: 2,
                      ),
                    ),
                    actions: [
                      QingyaHeaderIconButton(
                        icon: Icons.donut_large_outlined,
                        tooltip: '订阅额度',
                        onTap: () {},
                      ),
                      QingyaHeaderIconButton(
                        icon: Icons.search_rounded,
                        tooltip: '搜索',
                        onTap: () {},
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(HomeSproutHeaderBadge), findsOneWidget);

      await tester.tap(find.byType(HomeSproutHeaderBadge));
      await tester.pump(const Duration(milliseconds: 350));
      expect(tester.takeException(), isNull);
      expect(find.text('Lv.5 繁芽初绽'), findsOneWidget);
      expect(find.text('已达今日满级'), findsOneWidget);
    },
  );

  testWidgets(
    'Desktop HomePage does not duplicate sprout badge in header and hides sidebar entry when toggled off while keeping Dynamic Island enabled',
    (tester) async {
      await pumpApp(tester, size: const Size(1280, 800));

      final homeHeader = find.descendant(
        of: find.byType(HomePage),
        matching: find.byType(QingyaGlassHeader),
      );
      expect(
        tester.widget<QingyaGlassHeader>(homeHeader).titleTrailing,
        isNull,
      );
      // 默认开启时桌面侧栏展示「轻芽温室」入口
      expect(find.text('轻芽温室'), findsOneWidget);

      // 进入设置页关闭「轻芽温室」开关
      await tester.tap(find.text('设置'));
      await tester.pumpAndSettle();

      final settingsScroll = find.descendant(
        of: find.byType(SettingsPage),
        matching: find.byType(Scrollable),
      );
      final sproutSwitchLabel = find.descendant(
        of: find.byType(SettingsPage),
        matching: find.text('轻芽温室'),
      );
      await tester.scrollUntilVisible(
        sproutSwitchLabel,
        220,
        scrollable: settingsScroll.first,
      );
      await tester.pumpAndSettle();

      final switchRow = find.ancestor(
        of: sproutSwitchLabel,
        matching: find.byType(Row),
      );
      final toggle = find.descendant(
        of: switchRow.first,
        matching: find.byType(Switch),
      );
      await tester.tap(toggle);
      await tester.pumpAndSettle();

      // 侧栏「轻芽温室」入口应立即隐藏（仅剩设置页开关自身文案），且顶栏灵动岛保持开启
      expect(find.text('轻芽温室'), findsOneWidget);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(QingyaApp)),
      );
      final saved = container.read(settingsProvider);
      expect(saved.islandSproutEnabled, isFalse);
      expect(saved.islandEnabled, isTrue);
    },
  );
}
