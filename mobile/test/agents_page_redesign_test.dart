import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/pages/agents_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets(
    'AgentsPage renders Qingya pulse bar, quick filters, ghost add card, and adapts to 360px mobile without overflow',
    (tester) async {
      SharedPreferences.setMockInitialValues(const {'demo_mode': true});
      final prefs = await SharedPreferences.getInstance();

      // 1. 桌面宽屏：验证脉冲摘要、筛选切换与末尾虚线「添加更多代理」占位卡
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
          child: MaterialApp(
            theme: QingyaTheme.light(),
            home: const AgentsPage(managedByShell: true),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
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
}
