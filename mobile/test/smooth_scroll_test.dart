import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/widgets/common/glass_surface.dart';
import 'package:qingya/ui/widgets/common/smooth_scroll.dart';

void main() {
  testWidgets(
    'QingyaScrollController passes mouse wheel ticks directly with instant response on Windows/Linux',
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

        // 原生直出：滚轮触发当帧即到位 120，无缓动拖尾。
        await tester.pump();
        expect(ctrl.offset, closeTo(120.0, 0.5));

        // 连续再滚一格，立即到达 240。
        await tester.sendEventToBinding(pointer.scroll(const Offset(0, 120)));
        await tester.pump();
        expect(ctrl.offset, closeTo(240.0, 0.5));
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
