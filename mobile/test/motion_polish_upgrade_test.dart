import 'package:animations/animations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/app.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/theme/qingya_motion.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/pages/home_page.dart';
import 'package:qingya/ui/shell/responsive_layout.dart';
import 'package:qingya/ui/widgets/common/dashboard_card.dart';
import 'package:qingya/ui/widgets/common/glass_surface.dart';
import 'package:qingya/ui/widgets/common/interactive_stat_tiles.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  Future<SharedPreferences> pumpDesktopApp(
    WidgetTester tester, {
    Size size = const Size(1280, 820),
    Map<String, Object> initialPrefs = const {'demo_mode': true},
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    SharedPreferences.setMockInitialValues(initialPrefs);
    final prefs = await SharedPreferences.getInstance();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
        child: const QingyaApp(),
      ),
    );
    await tester.pumpAndSettle();
    return prefs;
  }

  testWidgets(
    'Settings reduced motion toggle persists and merges into QingyaMotionScope while header stays blur-free',
    (tester) async {
      final prefs = await pumpDesktopApp(tester);

      // 默认关闭精简动效：吸顶页头不再挂逐帧 BackdropFilter，保持轻透半透明分层与顶部微高光。
      expect(prefs.getBool('reduced_motion'), isNot(true));
      expect(
        find.descendant(
          of: find.byType(QingyaGlassHeader),
          matching: find.byType(BackdropFilter),
        ),
        findsNothing,
      );

      // 切到「设置」并选中「外观与显示」分组，确保精简动效开关可见。
      await tester.tap(find.text('设置').last);
      await tester.pumpAndSettle();

      final appearanceNav = find.text('外观与显示');
      expect(appearanceNav, findsWidgets);
      await tester.tap(appearanceNav.first);
      await tester.pumpAndSettle();

      final toggleLabel = find.text('精简动效');
      await tester.scrollUntilVisible(
        toggleLabel,
        200,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();
      expect(toggleLabel, findsOneWidget);

      // 找到「精简动效」同一行的 Switch 并打开。
      final switchRow = find.ancestor(
        of: toggleLabel,
        matching: find.byType(Row),
      );
      final reducedSwitch = find.descendant(
        of: switchRow.first,
        matching: find.byType(Switch),
      );
      expect(tester.widget<Switch>(reducedSwitch).value, isFalse);

      await tester.tap(reducedSwitch);
      await tester.pumpAndSettle();

      expect(tester.widget<Switch>(reducedSwitch).value, isTrue);
      expect(prefs.getBool('reduced_motion'), isTrue);

      // 应用内精简动效已联动 QingyaMotionScope 与 MediaQuery.disableAnimations，
      // 吸顶页头继续保持无 BackdropFilter 的轻盈半透明底。
      final ctx = tester.element(find.byType(QingyaGlassHeader).first);
      expect(QingyaMotion.isReducedNow(ctx), isTrue);
      expect(MediaQuery.disableAnimationsOf(ctx), isTrue);
      expect(
        find.descendant(
          of: find.byType(QingyaGlassHeader),
          matching: find.byType(BackdropFilter),
        ),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Desktop sidebar vertical spring indicator tracks rapid tab switches cleanly',
    (tester) async {
      await pumpDesktopApp(tester);

      final indicatorFinder = find.byKey(
        const ValueKey('sidebar-spring-indicator'),
      );
      expect(indicatorFinder, findsOneWidget);
      final initialTop = tester.getTopLeft(indicatorFinder).dy;

      // 连续快速点击不同导航项，验证弹簧指示条自然衔接、不抛错且保持内容区稳定宽度。
      await tester.tap(find.text('设备'));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('用量'));
      await tester.pump(const Duration(milliseconds: 60));
      await tester.pumpAndSettle();

      final movedTop = tester.getTopLeft(indicatorFinder).dy;
      expect(movedTop, greaterThan(initialTop + 20));
      expect(
        tester.getSize(find.byType(HomePage, skipOffstage: false)).width,
        closeTo(1060.0, 0.5),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Stacked detail drawer uses horizontal SharedAxisTransition across push, back, and breadcrumb jump',
    (tester) async {
      addTearDown(tester.view.reset);
      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;

      Widget buildHost({required bool reducedMotion}) {
        return MaterialApp(
          theme: QingyaTheme.light(),
          builder: (context, child) => QingyaMotionScope(
            reducedMotion: reducedMotion,
            child: MediaQuery(
              data: MediaQuery.of(context).copyWith(
                disableAnimations: reducedMotion,
              ),
              child: child!,
            ),
          ),
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: FilledButton(
                  onPressed: () {
                    showQingyaDetailDrawer<void>(
                      context,
                      title: '一级详情',
                      child: Builder(
                        builder: (l1Ctx) => Center(
                          child: FilledButton(
                            onPressed: () {
                              showQingyaDetailDrawer<void>(
                                l1Ctx,
                                title: '二级子代理',
                                child: Builder(
                                  builder: (l2Ctx) => Center(
                                    child: FilledButton(
                                      onPressed: () {
                                        showQingyaDetailDrawer<void>(
                                          l2Ctx,
                                          title: '三级调用',
                                          child: const Center(
                                            child: Text('三级正文'),
                                          ),
                                        );
                                      },
                                      child: const Text('进入三级'),
                                    ),
                                  ),
                                ),
                              );
                            },
                            child: const Text('进入二级'),
                          ),
                        ),
                      ),
                    );
                  },
                  child: const Text('打开抽屉'),
                ),
              ),
            ),
          ),
        );
      }

      // 常规动效模式：下钻与返回触发水平共享轴切换，面包屑可直达一级。
      await tester.pumpWidget(buildHost(reducedMotion: false));
      await tester.pumpAndSettle();

      await tester.tap(find.text('打开抽屉'));
      await tester.pumpAndSettle();
      expect(find.text('进入二级'), findsOneWidget);

      await tester.tap(find.text('进入二级'));
      await tester.pump(const Duration(milliseconds: 80));
      expect(find.byType(SharedAxisTransition), findsWidgets);
      final forwardSwitcher = tester.widget<QingyaSharedAxisSwitcher>(
        find.byType(QingyaSharedAxisSwitcher),
      );
      expect(forwardSwitcher.reverse, isFalse);
      await tester.pumpAndSettle();
      expect(find.text('进入三级'), findsOneWidget);

      await tester.tap(find.text('进入三级'));
      await tester.pumpAndSettle();
      expect(find.text('三级正文'), findsOneWidget);

      // 点返回图标：回到二级，方向为反向（reverse: true）。
      await tester.tap(find.byIcon(Icons.arrow_back_ios_new_rounded));
      await tester.pump(const Duration(milliseconds: 60));
      final backSwitcher = tester.widget<QingyaSharedAxisSwitcher>(
        find.byType(QingyaSharedAxisSwitcher),
      );
      expect(backSwitcher.reverse, isTrue);
      await tester.pumpAndSettle();
      expect(find.text('进入三级'), findsOneWidget);

      // 点面包屑「一级详情」：直跳回一级。
      await tester.tap(find.text('一级详情'));
      await tester.pumpAndSettle();
      expect(find.text('进入二级'), findsOneWidget);

      // 关闭抽屉。
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      // 精简动效模式：下钻直接收敛，不挂 SharedAxisTransition。
      await tester.pumpWidget(buildHost(reducedMotion: true));
      await tester.pumpAndSettle();

      await tester.tap(find.text('打开抽屉'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('进入二级'));
      await tester.pump();
      expect(find.byType(SharedAxisTransition), findsNothing);
      expect(find.text('进入三级'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Live data refresh updates rolling numbers without replaying QingyaEntrance or remounting cards',
    (tester) async {
      var mountCount = 0;
      var tokensText = '120K';
      var progress = 0.35;
      late StateSetter setHostState;

      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.dark(),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                setHostState = setState;
                return QingyaEntrance(
                  key: const ValueKey('live-card-stable'),
                  index: 0,
                  child: DashboardCard(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _MountCounterProbe(onInit: () => mountCount++),
                        QingyaRollingText(
                          text: tokensText,
                          style: const TextStyle(fontSize: 20),
                        ),
                        const SizedBox(height: 8),
                        QingyaProgressBar(
                          value: progress,
                          color: Colors.teal,
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      );

      // 首次入场完成后，卡片仅挂载一次。
      await tester.pumpAndSettle();
      expect(mountCount, equals(1));
      expect(find.text('120K'), findsOneWidget);

      // 模拟后台实时推送更新数值与进度：同一稳定键的卡片不应重播入场或重新挂载。
      setHostState(() {
        tokensText = '148K';
        progress = 0.62;
      });
      await tester.pump(const Duration(milliseconds: 50));
      expect(mountCount, equals(1));
      await tester.pumpAndSettle();
      expect(mountCount, equals(1));
      expect(find.text('148K'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'QingyaBreathingDot stops when offstage or reduced motion and resumes cleanly when visible again',
    (tester) async {
      Widget buildDot({
        required bool visible,
        required bool reduced,
      }) {
        return MaterialApp(
          theme: QingyaTheme.light(),
          home: QingyaMotionScope(
            reducedMotion: reduced,
            child: ShellBranchScope(
              visible: visible,
              child: const Scaffold(
                body: Center(
                  child: QingyaBreathingDot(
                    color: Colors.amber,
                    size: 8,
                    breathing: true,
                  ),
                ),
              ),
            ),
          ),
        );
      }

      // 1. 可见 + 正常动效：挂载带光环的呼吸 Stack。
      await tester.pumpWidget(buildDot(visible: true, reduced: false));
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.descendant(
          of: find.byType(QingyaBreathingDot),
          matching: find.byType(Stack),
        ),
        findsOneWidget,
      );

      // 2. 离屏隐藏：立即停表并移除光环 Stack，pumpAndSettle 直接收敛。
      await tester.pumpWidget(buildDot(visible: false, reduced: false));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(QingyaBreathingDot),
          matching: find.byType(Stack),
        ),
        findsNothing,
      );

      // 3. 重新切回可见：复用单个动画控制器，恢复呼吸且不抛多重 ticker 异常。
      await tester.pumpWidget(buildDot(visible: true, reduced: false));
      await tester.pump(const Duration(milliseconds: 200));
      expect(
        find.descendant(
          of: find.byType(QingyaBreathingDot),
          matching: find.byType(Stack),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      // 4. 开启精简动效：立即停止呼吸并收敛。
      await tester.pumpWidget(buildDot(visible: true, reduced: true));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(QingyaBreathingDot),
          matching: find.byType(Stack),
        ),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );
}

class _MountCounterProbe extends StatefulWidget {
  const _MountCounterProbe({required this.onInit});

  final VoidCallback onInit;

  @override
  State<_MountCounterProbe> createState() => _MountCounterProbeState();
}

class _MountCounterProbeState extends State<_MountCounterProbe> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
