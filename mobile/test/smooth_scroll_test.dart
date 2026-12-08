import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/widgets/common/glass_surface.dart';
import 'package:qingya/ui/widgets/common/smooth_scroll.dart';

void main() {
  testWidgets(
    'QingyaScrollController smoothly interpolates discrete mouse wheel ticks on Windows/Linux',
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

        // 首帧微推进，应处于渐进平滑过程而非一步跳死到 120。
        await tester.pump(const Duration(milliseconds: 16));
        expect(ctrl.offset, greaterThan(0.0));
        expect(ctrl.offset, lessThan(120.0));

        // 连续叠滚第二次，应无缝累加目标到 240 并最终平稳落位。
        await tester.sendEventToBinding(pointer.scroll(const Offset(0, 120)));
        await tester.pumpAndSettle();
        expect(ctrl.offset, closeTo(240.0, 1.0));
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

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
      final scaleWidget = tester.widget<AnimatedScale>(
        find.ancestor(of: card0, matching: find.byType(AnimatedScale)).first,
      );
      expect(scaleWidget.scale, 1.0);

      // 立即开始拖动滚动应取消按压延迟定时器，不触发缩放与误点。
      await gesture.moveBy(const Offset(0, -140));
      await tester.pump(const Duration(milliseconds: 80));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(tapped, isFalse);
    },
  );
}
