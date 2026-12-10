import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/repo/status_repository.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/widgets/common/glass_surface.dart';
import 'package:qingya/ui/widgets/common/liquid_nav_bar.dart';
import 'package:qingya/ui/widgets/common/smooth_scroll.dart';

void main() {
  testWidgets(
    'QingyaScrollController smoothly interpolates discrete mouse wheel ticks and settles briskly on Windows/Linux',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      try {
        final ctrl = QingyaScrollController();
        addTearDown(ctrl.dispose);

        await tester.pumpWidget(
          MaterialApp(
            scrollBehavior: const QingyaScrollBehavior(),
            theme: QingyaTheme.dark(),
            home: Scaffold(
              body: ListView.builder(
                controller: ctrl,
                itemCount: 80,
                itemExtent: 64,
                itemBuilder: (_, i) => ListTile(title: Text('Row $i')),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(ctrl.offset, 0.0);

        final center = tester.getCenter(find.byType(ListView));
        final pointer = TestPointer(1, PointerDeviceKind.mouse);
        await tester.sendEventToBinding(pointer.hover(center));
        await tester.sendEventToBinding(pointer.scroll(const Offset(0, 120)));

        // 首帧启动平滑过渡：已明显响应但未生硬一步跳满 120。
        await tester.pump(const Duration(milliseconds: 16));
        expect(ctrl.offset, greaterThan(15.0));
        expect(ctrl.offset, lessThan(118.0));

        // 连续再滚一格，叠加目标并在短时间常数内利落落位至 240。
        await tester.sendEventToBinding(pointer.scroll(const Offset(0, 120)));
        await tester.pumpAndSettle();
        expect(ctrl.offset, closeTo(240.0, 0.5));

        // 中途反向滚轮应立即转向，无拖尾回扯。
        await tester.sendEventToBinding(pointer.scroll(const Offset(0, 120)));
        await tester.pump(const Duration(milliseconds: 16));
        final mid = ctrl.offset;
        await tester.sendEventToBinding(pointer.scroll(const Offset(0, -120)));
        await tester.pumpAndSettle();
        expect(ctrl.offset, closeTo(mid - 120.0, 1.5));
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'QingyaScrollController passes wheel ticks directly when reduced motion is enabled',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      try {
        final ctrl = QingyaScrollController();
        addTearDown(ctrl.dispose);

        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(disableAnimations: true),
            child: MaterialApp(
              scrollBehavior: const QingyaScrollBehavior(),
              theme: QingyaTheme.dark(),
              home: Scaffold(
                body: ListView.builder(
                  controller: ctrl,
                  itemCount: 40,
                  itemExtent: 64,
                  itemBuilder: (_, i) => ListTile(title: Text('Row $i')),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final center = tester.getCenter(find.byType(ListView));
        final pointer = TestPointer(2, PointerDeviceKind.mouse);
        await tester.sendEventToBinding(pointer.hover(center));
        await tester.sendEventToBinding(pointer.scroll(const Offset(0, 120)));
        await tester.pump();

        expect(ctrl.offset, closeTo(120.0, 0.5));
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'QingyaGlassHeader and LiquidGlassNavBar avoid per-frame BackdropFilter during scroll',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.light(),
          home: Scaffold(
            body: Column(
              children: [
                const QingyaGlassHeader(title: '总览'),
                Expanded(
                  child: Stack(
                    children: [
                      ListView.builder(
                        itemCount: 20,
                        itemBuilder: (_, i) => ListTile(title: Text('Item $i')),
                      ),
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child: LiquidGlassNavBar(
                          currentIndex: 0,
                          onTap: (_) {},
                          items: const [
                            LiquidNavItem(
                              label: '总览',
                              icon: Icons.home_outlined,
                              activeIcon: Icons.home_rounded,
                            ),
                            LiquidNavItem(
                              label: '会话',
                              icon: Icons.chat_bubble_outline,
                              activeIcon: Icons.chat_bubble,
                            ),
                            LiquidNavItem(
                              label: '设备',
                              icon: Icons.devices_outlined,
                              activeIcon: Icons.devices,
                            ),
                            LiquidNavItem(
                              label: '用量',
                              icon: Icons.insights_outlined,
                              activeIcon: Icons.insights,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(BackdropFilter), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  test('StatusSnapshot signatures isolate unrelated session updates', () {
    const m1 = Machine(
      machineId: 'm1',
      machineName: 'Alpha',
      platform: 'linux',
      online: true,
    );
    const m2 = Machine(
      machineId: 'm2',
      machineName: 'Beta',
      platform: 'windows',
      online: true,
    );
    const s1 = Session(
      machineId: 'm1',
      agent: 'claude',
      sessionId: 's1',
      displayName: 'proj',
      state: SessionState.working,
      message: 'step 1',
      realUsage: 100,
    );
    const s2a = Session(
      machineId: 'm2',
      agent: 'codex',
      sessionId: 's2',
      displayName: 'other',
      state: SessionState.working,
      message: 'tick 1',
      realUsage: 200,
    );
    const s2b = Session(
      machineId: 'm2',
      agent: 'codex',
      sessionId: 's2',
      displayName: 'other',
      state: SessionState.done,
      message: 'tick 2',
      realUsage: 500,
    );

    const snapA = StatusSnapshot(
      connected: true,
      machines: [m1, m2],
      sessions: [s1, s2a],
    );
    const snapB = StatusSnapshot(
      connected: true,
      machines: [m1, m2],
      sessions: [s1, s2b],
    );

    expect(snapA.machinesWorkspaceSignature, snapB.machinesWorkspaceSignature);
    expect(
      snapA.machineDetailSignature('m1'),
      snapB.machineDetailSignature('m1'),
    );
    expect(
      snapA.machineDetailSignature('m2'),
      isNot(snapB.machineDetailSignature('m2')),
    );
  });

  testWidgets(
    'QingyaTapScale delays press scale so touch-to-scroll starts without jitter',
    (tester) async {
      var tapped = false;
      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.dark(),
          home: Scaffold(
            body: ListView.builder(
              itemCount: 30,
              itemExtent: 80,
              itemBuilder: (_, i) => QingyaTapScale(
                onTap: () => tapped = true,
                child: Container(
                  margin: const EdgeInsets.all(8),
                  color: Colors.blueGrey,
                  child: Text('Card $i'),
                ),
              ),
            ),
          ),
        ),
      );

      final card0 = find.text('Card 0');
      final gesture = await tester.startGesture(tester.getCenter(card0));
      await tester.pump(const Duration(milliseconds: 16));

      // 刚按下 16ms 内尚未进入缩放态，避免开始滑动瞬间卡片抖缩。
      final scaleTransform = tester.widget<Transform>(
        find.ancestor(of: card0, matching: find.byType(Transform)).first,
      );
      expect(scaleTransform.transform.getMaxScaleOnAxis(), closeTo(1.0, 0.001));

      // 立即开始拖动滚动应取消按压延迟定时器，不触发缩放与误点。
      await gesture.moveBy(const Offset(0, -140));
      await tester.pump(const Duration(milliseconds: 80));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(tapped, isFalse);
    },
  );
}
