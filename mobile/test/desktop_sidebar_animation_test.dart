import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/app.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/ui/pages/devices_page.dart';
import 'package:qingya/ui/pages/home_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  Future<void> pumpDesktopApp(
    WidgetTester tester, {
    Size size = const Size(1280, 800),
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
    'Desktop sidebar slides via translation while locking content width during animation',
    (tester) async {
      await pumpDesktopApp(tester);

      final homeFinder = find.byType(HomePage);
      expect(tester.getTopLeft(homeFinder).dx, closeTo(220.0, 0.5));
      expect(tester.getSize(homeFinder).width, closeTo(1060.0, 0.5));

      // 验证右侧顶栏按钮在 Transform.translate 下命中检测正常
      final refreshBtn = find.descendant(
        of: homeFinder,
        matching: find.byTooltip('刷新'),
      );
      expect(refreshBtn, findsOneWidget);
      await tester.tap(refreshBtn);
      await tester.pumpAndSettle();

      // 1. 收起侧栏：动画期间内容宽度锁定在较宽尺寸（1211），仅水平平移
      await tester.tap(find.byTooltip('收起侧栏'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final collapseMid1X = tester.getTopLeft(homeFinder).dx;
      expect(tester.getSize(homeFinder).width, closeTo(1211.0, 0.5));
      expect(collapseMid1X, lessThan(220.0));
      expect(collapseMid1X, greaterThan(69.0));

      await tester.pump(const Duration(milliseconds: 70));
      final collapseMid2X = tester.getTopLeft(homeFinder).dx;
      expect(tester.getSize(homeFinder).width, closeTo(1211.0, 0.5));
      expect(collapseMid2X, lessThan(collapseMid1X));
      expect(collapseMid2X, greaterThan(69.0));

      await tester.pumpAndSettle();
      expect(tester.getTopLeft(homeFinder).dx, closeTo(69.0, 0.5));
      expect(tester.getSize(homeFinder).width, closeTo(1211.0, 0.5));

      // 2. 展开侧栏：动画期间内容宽度继续锁定在 1211，结束后再一次性收敛到 1060
      await tester.tap(find.byTooltip('展开侧栏'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final expandMid1X = tester.getTopLeft(homeFinder).dx;
      expect(tester.getSize(homeFinder).width, closeTo(1211.0, 0.5));
      expect(expandMid1X, greaterThan(69.0));
      expect(expandMid1X, lessThan(220.0));

      await tester.pump(const Duration(milliseconds: 70));
      final expandMid2X = tester.getTopLeft(homeFinder).dx;
      expect(tester.getSize(homeFinder).width, closeTo(1211.0, 0.5));
      expect(expandMid2X, greaterThan(expandMid1X));
      expect(expandMid2X, lessThan(220.0));

      await tester.pumpAndSettle();
      expect(tester.getTopLeft(homeFinder).dx, closeTo(220.0, 0.5));
      expect(tester.getSize(homeFinder).width, closeTo(1060.0, 0.5));

      // 3. 动画中途折返：从当前视觉位置平滑回弹，不跳变不报错
      await tester.tap(find.byTooltip('收起侧栏'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      final reverseStartX = tester.getTopLeft(homeFinder).dx;
      expect(reverseStartX, greaterThan(69.0));
      expect(reverseStartX, lessThan(220.0));

      await tester.tap(find.byTooltip('展开侧栏'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      final reverseMidX = tester.getTopLeft(homeFinder).dx;
      expect(reverseMidX, greaterThan(reverseStartX));
      expect(tester.getSize(homeFinder).width, closeTo(1211.0, 0.5));

      await tester.pumpAndSettle();
      expect(tester.getTopLeft(homeFinder).dx, closeTo(220.0, 0.5));
      expect(tester.getSize(homeFinder).width, closeTo(1060.0, 0.5));
    },
  );

  testWidgets(
    'Offstage tabs freeze layout during sidebar resize and catch up when shown',
    (tester) async {
      await pumpDesktopApp(tester);

      final homeFinder = find.byType(HomePage, skipOffstage: false);
      expect(tester.getSize(homeFinder).width, closeTo(1060.0, 0.5));

      // 切换到「设备」页，让「总览」进入后台离屏隐藏态
      await tester.tap(find.text('设备'));
      await tester.pumpAndSettle();

      final devicesFinder = find.byType(DevicesPage);
      expect(tester.getSize(devicesFinder).width, closeTo(1060.0, 0.5));

      // 收起侧栏：当前可见页更新到 1211，后台隐藏的总览页保持冻结的 1060 不参与重排
      await tester.tap(find.byTooltip('收起侧栏'));
      await tester.pumpAndSettle();
      expect(tester.getSize(devicesFinder).width, closeTo(1211.0, 0.5));
      expect(tester.getSize(homeFinder).width, closeTo(1060.0, 0.5));

      // 切回「总览」页：恢复可见后立即按当前宽度 1211 完成布局
      await tester.tap(find.byIcon(Icons.grid_view_outlined));
      await tester.pumpAndSettle();
      expect(tester.getSize(homeFinder).width, closeTo(1211.0, 0.5));
    },
  );

  testWidgets(
    'Offstage tabs exclude keyboard focus and semantics while hidden',
    (tester) async {
      await pumpDesktopApp(tester);

      final homeFinder = find.byType(HomePage, skipOffstage: false);
      final homeFocusBefore = tester.widget<ExcludeFocus>(
        find.ancestor(
          of: homeFinder,
          matching: find.byType(ExcludeFocus),
        ).first,
      );
      final homeSemanticsBefore = tester.widget<ExcludeSemantics>(
        find.ancestor(
          of: homeFinder,
          matching: find.byType(ExcludeSemantics),
        ).first,
      );
      expect(homeFocusBefore.excluding, isFalse);
      expect(homeSemanticsBefore.excluding, isFalse);

      // 切换到「设备」页：隐藏的「总览」分支同时排除焦点与语义，当前「设备」分支保持可达
      await tester.tap(find.text('设备'));
      await tester.pumpAndSettle();

      final homeFocusHidden = tester.widget<ExcludeFocus>(
        find
            .ancestor(
              of: homeFinder,
              matching: find.byType(ExcludeFocus, skipOffstage: false),
            )
            .first,
      );
      final homeSemanticsHidden = tester.widget<ExcludeSemantics>(
        find
            .ancestor(
              of: homeFinder,
              matching: find.byType(ExcludeSemantics, skipOffstage: false),
            )
            .first,
      );
      expect(homeFocusHidden.excluding, isTrue);
      expect(homeSemanticsHidden.excluding, isTrue);

      final devicesFinder = find.byType(DevicesPage);
      final devicesFocus = tester.widget<ExcludeFocus>(
        find.ancestor(
          of: devicesFinder,
          matching: find.byType(ExcludeFocus),
        ).first,
      );
      final devicesSemantics = tester.widget<ExcludeSemantics>(
        find.ancestor(
          of: devicesFinder,
          matching: find.byType(ExcludeSemantics),
        ).first,
      );
      expect(devicesFocus.excluding, isFalse);
      expect(devicesSemantics.excluding, isFalse);
    },
  );
}
