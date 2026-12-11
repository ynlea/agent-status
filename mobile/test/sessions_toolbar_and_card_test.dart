import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/app.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/pages/sessions_page.dart';
import 'package:qingya/ui/widgets/common/glass_surface.dart';
import 'package:qingya/ui/widgets/session_card.dart';
import 'package:qingya/ui/widgets/session_live_flow_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  Future<void> pumpSessions(
    WidgetTester tester, {
    required Size size,
    double textScale = 1.0,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    SharedPreferences.setMockInitialValues(const {'demo_mode': true});
    final prefs = await SharedPreferences.getInstance();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
        child: MediaQuery(
          data: MediaQueryData(
            size: size,
            textScaler: TextScaler.linear(textScale),
            disableAnimations: true,
          ),
          child: const QingyaApp(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    if (size.width >= 720 && size.width < 1080) {
      await tester.tap(find.byIcon(Icons.bolt_outlined).first);
    } else {
      await tester.tap(find.text('会话').first);
    }
    await tester.pumpAndSettle();
  }

  testWidgets(
      'Desktop expanded SessionsPage puts status, expandable search and sort dropdown in header with compact cards',
      (tester) async {
    await pumpSessions(tester, size: const Size(1280, 800));
    expect(tester.takeException(), isNull);

    final header = find.descendant(
      of: find.byType(SessionsPage),
      matching: find.byType(QingyaGlassHeader),
    );
    expect(header, findsOneWidget);
    // 1280px 宽屏全收进单行顶栏，不占 bottom 额外行
    expect(tester.widget<QingyaGlassHeader>(header).bottom, isNull);
    expect(
      find.descendant(of: header, matching: find.byTooltip('搜索会话')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: header, matching: find.text('紧急度')),
      findsOneWidget,
    );

    // 点击搜索图标向左展开输入框并测试收起
    await tester.tap(
      find.descendant(of: header, matching: find.byTooltip('搜索会话')),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      find.descendant(of: header, matching: find.byType(TextField)),
      findsOneWidget,
    );

    await tester.tap(
      find.descendant(of: header, matching: find.byTooltip('收起搜索')),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: header, matching: find.byTooltip('搜索会话')),
      findsOneWidget,
    );

    // 桌面宽屏默认呈现三栏流向中枢，切到列表模式校验紧凑卡片高度（不再被硬撑到 184px）
    expect(find.byType(SessionLiveFlowPanel), findsOneWidget);
    await tester.tap(find.text('列表'));
    await tester.pumpAndSettle();
    final firstCard = find.byType(SessionCard).first;
    expect(firstCard, findsOneWidget);
    final cardSize = tester.getSize(firstCard);
    expect(cardSize.height, lessThan(160));
  });

  testWidgets(
      'Desktop medium SessionsPage places status bar in header bottom cleanly without overflow',
      (tester) async {
    await pumpSessions(tester, size: const Size(900, 760));
    expect(tester.takeException(), isNull);

    final header = find.descendant(
      of: find.byType(SessionsPage),
      matching: find.byType(QingyaGlassHeader),
    );
    expect(tester.widget<QingyaGlassHeader>(header).bottom, isNotNull);

    await tester.tap(
      find.descendant(of: header, matching: find.byTooltip('搜索会话')),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Mobile 360px SessionsPage handles expandable search and compact cards cleanly at 1.25x scale',
      (tester) async {
    const size = Size(360, 800);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    SharedPreferences.setMockInitialValues(const {'demo_mode': true});
    final prefs = await SharedPreferences.getInstance();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
        child: MaterialApp(
          theme: QingyaTheme.dark(),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(1.25),
              disableAnimations: true,
            ),
            child: child!,
          ),
          home: const SessionsPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final page = find.byType(SessionsPage);
    final searchBtn =
        find.descendant(of: page, matching: find.byTooltip('搜索会话'));
    expect(searchBtn, findsOneWidget);

    await tester.tap(searchBtn);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      find.descendant(of: page, matching: find.byType(TextField)),
      findsOneWidget,
    );

    await tester.tap(
      find.descendant(of: page, matching: find.byTooltip('收起搜索')),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(SessionCard), findsWidgets);
  });
}
