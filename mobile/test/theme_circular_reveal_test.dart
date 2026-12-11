import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_motion.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/theme/qingya_theme_reveal.dart';
import 'package:qingya/ui/shell/responsive_layout.dart';
import 'package:qingya/ui/widgets/common/dashboard_card.dart';
import 'package:qingya/ui/widgets/common/glass_surface.dart';

void main() {
  Widget buildRevealHarness({
    required QingyaThemeRevealController controller,
    required ValueNotifier<AppThemeMode> modeNotifier,
    required void Function(Offset? origin) onOriginCaptured,
    bool reducedMotion = false,
  }) {
    return ValueListenableBuilder<AppThemeMode>(
      valueListenable: modeNotifier,
      builder: (context, mode, _) {
        return QingyaThemeRevealHost(
          controller: controller,
          builder: (context, isRevealing) {
            return MaterialApp(
              theme: QingyaTheme.light(),
              darkTheme: QingyaTheme.dark(),
              themeMode: switch (mode) {
                AppThemeMode.system => ThemeMode.system,
                AppThemeMode.light => ThemeMode.light,
                AppThemeMode.dark => ThemeMode.dark,
              },
              themeAnimationDuration:
                  (isRevealing || reducedMotion)
                      ? Duration.zero
                      : kThemeAnimationDuration,
              home: QingyaMotionScope(
                reducedMotion: reducedMotion,
                child: QingyaThemeToggleScope(
                  onToggle: ({Offset? origin}) {
                    onOriginCaptured(origin);
                    final next = modeNotifier.value == AppThemeMode.dark
                        ? AppThemeMode.light
                        : AppThemeMode.dark;
                    controller.trigger(
                      origin: origin,
                      reducedMotion: reducedMotion,
                      onSwitchTheme: () => modeNotifier.value = next,
                    );
                  },
                  onSetThemeMode: (next, {Offset? origin}) {
                    onOriginCaptured(origin);
                    controller.trigger(
                      origin: origin,
                      reducedMotion: reducedMotion,
                      onSwitchTheme: () => modeNotifier.value = next,
                    );
                  },
                  child: Scaffold(
                    body: Column(
                      children: [
                        const QingyaGlassHeader(title: '会话'),
                        Expanded(
                          child: Center(
                            child: Builder(
                              builder: (ctx) => SegmentedToggle<AppThemeMode>(
                                value: mode,
                                options: const [
                                  (AppThemeMode.light, '浅色'),
                                  (AppThemeMode.dark, '深色'),
                                ],
                                onChanged: (m) => modeNotifier.value = m,
                                onChangedWithOrigin: (m, origin) {
                                  QingyaThemeToggleScope.maybeOf(ctx)
                                      ?.onSetThemeMode
                                      ?.call(m, origin: origin);
                                },
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  testWidgets(
    'Header theme toggle passes button center origin, plays circular reveal, and cleans up overlay',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final controller = QingyaThemeRevealController();
      final mode = ValueNotifier<AppThemeMode>(AppThemeMode.light);
      addTearDown(mode.dispose);
      Offset? capturedOrigin;

      await tester.pumpWidget(
        buildRevealHarness(
          controller: controller,
          modeNotifier: mode,
          onOriginCaptured: (o) => capturedOrigin = o,
        ),
      );
      await tester.pumpAndSettle();

      final toggleIcon = find.byIcon(Icons.dark_mode_rounded);
      expect(toggleIcon, findsOneWidget);
      final expectedCenter = tester.getCenter(toggleIcon);

      await tester.tap(toggleIcon);
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 140));

      expect(capturedOrigin, isNotNull);
      expect((capturedOrigin! - expectedCenter).distance, lessThan(2.0));
      expect(controller.isAnimating, isTrue);
      expect(
        find.byKey(const ValueKey('qingya-theme-reveal-overlay')),
        findsOneWidget,
      );
      expect(mode.value, AppThemeMode.dark);
      expect(find.byIcon(Icons.light_mode_rounded), findsOneWidget);

      await tester.pumpAndSettle();
      expect(controller.isAnimating, isFalse);
      expect(
        find.byKey(const ValueKey('qingya-theme-reveal-overlay')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Slow theme rebuild frame does not swallow circular reveal animation duration',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final controller = QingyaThemeRevealController();
      final mode = ValueNotifier<AppThemeMode>(AppThemeMode.light);
      addTearDown(mode.dispose);

      await tester.pumpWidget(
        buildRevealHarness(
          controller: controller,
          modeNotifier: mode,
          onOriginCaptured: (_) {},
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.dark_mode_rounded));
      // 模拟主题重建首帧耗时 1.2 秒：动画应等重建帧提交完成后才开始计时，不被吞掉。
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1200));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 160));

      expect(mode.value, AppThemeMode.dark);
      expect(controller.isAnimating, isTrue);
      expect(
        find.byKey(const ValueKey('qingya-theme-reveal-overlay')),
        findsOneWidget,
      );

      await tester.pumpAndSettle();
      expect(controller.isAnimating, isFalse);
      expect(
        find.byKey(const ValueKey('qingya-theme-reveal-overlay')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Rapid mid-animation theme toggles interrupt cleanly without texture or paint errors',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final controller = QingyaThemeRevealController();
      final mode = ValueNotifier<AppThemeMode>(AppThemeMode.light);
      addTearDown(mode.dispose);

      await tester.pumpWidget(
        buildRevealHarness(
          controller: controller,
          modeNotifier: mode,
          onOriginCaptured: (_) {},
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.dark_mode_rounded));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      expect(controller.isAnimating, isTrue);
      expect(mode.value, AppThemeMode.dark);

      // 动画进行中立刻再次切换回浅色，验证中断承接稳定。
      await tester.tap(find.byIcon(Icons.light_mode_rounded));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      expect(controller.isAnimating, isTrue);
      expect(mode.value, AppThemeMode.light);

      await tester.pumpAndSettle();
      expect(controller.isAnimating, isFalse);
      expect(
        find.byKey(const ValueKey('qingya-theme-reveal-overlay')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Settings segmented toggle passes tapped segment center and plays circular reveal',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final controller = QingyaThemeRevealController();
      final mode = ValueNotifier<AppThemeMode>(AppThemeMode.light);
      addTearDown(mode.dispose);
      Offset? capturedOrigin;

      await tester.pumpWidget(
        buildRevealHarness(
          controller: controller,
          modeNotifier: mode,
          onOriginCaptured: (o) => capturedOrigin = o,
        ),
      );
      await tester.pumpAndSettle();

      final darkSegment = find.text('深色');
      final expectedCenter = tester.getCenter(darkSegment);

      await tester.tap(darkSegment);
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      expect(capturedOrigin, isNotNull);
      expect((capturedOrigin! - expectedCenter).distance, lessThan(4.0));
      expect(controller.isAnimating, isTrue);
      expect(mode.value, AppThemeMode.dark);

      await tester.pumpAndSettle();
      expect(controller.isAnimating, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'QingyaTheme caches ThemeData instances per preset and brightness',
    (tester) async {
      expect(identical(QingyaTheme.light(), QingyaTheme.light()), isTrue);
      expect(identical(QingyaTheme.dark(), QingyaTheme.dark()), isTrue);
      expect(
        identical(
          QingyaTheme.dark(preset: AppColorPreset.slate),
          QingyaTheme.dark(preset: AppColorPreset.slate),
        ),
        isTrue,
      );
    },
  );

  testWidgets(
    'Reduced motion skips circular reveal overlay and switches theme directly',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final controller = QingyaThemeRevealController();
      final mode = ValueNotifier<AppThemeMode>(AppThemeMode.light);
      addTearDown(mode.dispose);

      await tester.pumpWidget(
        buildRevealHarness(
          controller: controller,
          modeNotifier: mode,
          onOriginCaptured: (_) {},
          reducedMotion: true,
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.dark_mode_rounded));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      expect(controller.isAnimating, isFalse);
      expect(
        find.byKey(const ValueKey('qingya-theme-reveal-overlay')),
        findsNothing,
      );
      expect(mode.value, AppThemeMode.dark);
      expect(tester.takeException(), isNull);
    },
  );
}
