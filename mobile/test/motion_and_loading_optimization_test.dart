import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/shell/responsive_layout.dart';
import 'package:qingya/ui/widgets/common/glass_surface.dart';
import 'package:qingya/ui/widgets/common/interactive_stat_tiles.dart';
import 'package:qingya/ui/widgets/common/liquid_nav_bar.dart';
import 'package:qingya/ui/widgets/common/skeleton.dart';

void main() {
  Widget wrapApp(
    Widget home, {
    bool dark = false,
    bool disableAnimations = false,
  }) {
    return MaterialApp(
      theme: dark ? QingyaTheme.dark() : QingyaTheme.light(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          disableAnimations: disableAnimations,
        ),
        child: child!,
      ),
      home: home,
    );
  }

  testWidgets(
    'New page skeletons render with zero overflow across mobile and desktop and settle when reduced motion is enabled',
    (tester) async {
      addTearDown(tester.view.reset);

      for (final size in const [Size(360, 800), Size(820, 820), Size(1280, 860)]) {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;

        await tester.pumpWidget(
          wrapApp(
            Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const QingyaHomeSkeleton(),
                    const SizedBox(height: 16),
                    QingyaSessionsSkeleton(columns: size.width >= 1040 ? 3 : 1),
                    const SizedBox(height: 16),
                    QingyaDevicesSkeleton(useTable: size.width >= 1040),
                    const SizedBox(height: 16),
                    const QingyaChannelBarsSkeleton(itemCount: 4),
                  ],
                ),
              ),
            ),
            dark: size.width >= 1040,
            disableAnimations: true,
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(
          wrapApp(
            const Scaffold(body: QingyaSproutGardenSkeleton()),
            disableAnimations: true,
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Desktop QingyaGlassHeader renders zero-height-impact refresh progress line and settles cleanly',
    (tester) async {
      addTearDown(tester.view.reset);
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      await tester.pumpWidget(
        wrapApp(
          const Scaffold(
            body: Column(
              children: [
                QingyaGlassHeader(title: '总览', loading: false),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final idleHeight = tester.getSize(find.byType(QingyaGlassHeader)).height;

      await tester.pumpWidget(
        wrapApp(
          Scaffold(
            body: Column(
              children: [
                QingyaGlassHeader(
                  title: '总览',
                  actions: [
                    QingyaHeaderIconButton(
                      icon: Icons.refresh_rounded,
                      tooltip: '刷新',
                      loading: true,
                      onTap: () {},
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));
      final loadingHeight =
          tester.getSize(find.byType(QingyaGlassHeader)).height;
      expect(loadingHeight, equals(idleHeight));
      expect(tester.takeException(), isNull);

      // 关闭刷新后进度线立即停表，pumpAndSettle 正常收敛。
      await tester.pumpWidget(
        wrapApp(
          const Scaffold(
            body: Column(
              children: [
                QingyaGlassHeader(title: '总览', loading: false),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 减弱动态效果开启且刷新中也能直接收敛（无循环 ticker）。
      await tester.pumpWidget(
        wrapApp(
          const Scaffold(
            body: Column(
              children: [
                QingyaGlassHeader(title: '总览', loading: true),
              ],
            ),
          ),
          disableAnimations: true,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Adaptive sheet and detail drawer open and dismiss cleanly on desktop and mobile with reduced motion',
    (tester) async {
      addTearDown(tester.view.reset);

      for (final entry in const [
        (Size(1280, 800), false),
        (Size(1280, 800), true),
        (Size(390, 844), false),
        (Size(390, 844), true),
      ]) {
        tester.view.physicalSize = entry.$1;
        tester.view.devicePixelRatio = 1.0;

        await tester.pumpWidget(
          wrapApp(
            Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      FilledButton(
                        onPressed: () => showQingyaAdaptiveSheet<void>(
                          context: context,
                          builder: (ctx) => Padding(
                            padding: const EdgeInsets.all(20),
                            child: TextButton(
                              onPressed: () => Navigator.of(ctx).pop(),
                              child: const Text('关闭弹层'),
                            ),
                          ),
                        ),
                        child: const Text('打开弹层'),
                      ),
                      FilledButton(
                        onPressed: () => showQingyaDetailDrawer<void>(
                          context,
                          title: '详情',
                          child: const Center(child: Text('抽屉内容')),
                        ),
                        child: const Text('打开抽屉'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            disableAnimations: entry.$2,
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('打开弹层'));
        await tester.pumpAndSettle();
        expect(find.text('关闭弹层'), findsOneWidget);
        await tester.tap(find.text('关闭弹层'));
        await tester.pumpAndSettle();
        expect(find.text('关闭弹层'), findsNothing);

        if (entry.$1.width >= 1080) {
          await tester.tap(find.text('打开抽屉'));
          await tester.pumpAndSettle();
          expect(find.text('抽屉内容'), findsOneWidget);
          await tester.tapAt(const Offset(10, 10));
          await tester.pumpAndSettle();
          expect(find.text('抽屉内容'), findsNothing);
        }
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Reduced motion disables animated wrappers on nav bar, rolling text, and tap scale',
    (tester) async {
      addTearDown(tester.view.reset);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;

      var idx = 0;
      var value = '120K';
      late StateSetter hostSetState;

      await tester.pumpWidget(
        wrapApp(
          StatefulBuilder(
            builder: (context, setState) {
              hostSetState = setState;
              return Scaffold(
                body: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    QingyaRollingText(
                      text: value,
                      style: const TextStyle(fontSize: 20),
                    ),
                    QingyaTapScale(
                      onTap: () {},
                      child: const Text('轻点反馈'),
                    ),
                  ],
                ),
                bottomNavigationBar: LiquidGlassNavBar(
                  currentIndex: idx,
                  onTap: (next) => setState(() => idx = next),
                  items: const [
                    LiquidNavItem(
                      label: '总览',
                      icon: Icons.home_outlined,
                      activeIcon: Icons.home_rounded,
                    ),
                    LiquidNavItem(
                      label: '会话',
                      icon: Icons.chat_bubble_outline,
                      activeIcon: Icons.chat_bubble_rounded,
                    ),
                  ],
                ),
              );
            },
          ),
          disableAnimations: true,
        ),
      );
      await tester.pumpAndSettle();

      // 减弱动态效果开启时，QingyaRollingText 与 QingyaTapScale 不挂载额外动画包装。
      expect(find.byType(AnimatedSwitcher), findsNothing);
      expect(find.byType(AnimatedScale), findsNothing);

      hostSetState(() {
        idx = 1;
        value = '256K';
      });
      await tester.pump();
      expect(find.text('256K'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Page transition, disconnect banner, and collapsible section honor reduced motion',
    (tester) async {
      addTearDown(tester.view.reset);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;

      await tester.pumpWidget(
        wrapApp(
          Builder(
            builder: (context) => Scaffold(
              body: Column(
                children: [
                  const QingyaDisconnectBanner(
                    connected: false,
                    error: '连接已断开',
                  ),
                  const QingyaCollapsibleSection(
                    title: '诊断详情',
                    child: Text('明细内容'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const Scaffold(
                          body: Center(child: Text('子页面')),
                        ),
                      ),
                    ),
                    child: const Text('进入子页'),
                  ),
                ],
              ),
            ),
          ),
          disableAnimations: true,
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('诊断详情'));
      await tester.pumpAndSettle();
      expect(find.text('明细内容'), findsOneWidget);

      await tester.tap(find.text('进入子页'));
      await tester.pumpAndSettle();
      expect(find.text('子页面'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
