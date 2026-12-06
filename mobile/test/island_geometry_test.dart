import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/desktop/desktop_platform.dart';
import 'package:qingya/data/desktop/island_geometry.dart';

void main() {
  group('island fixed-anchor drift prevention', () {
    test('50 notification expand/collapse cycles produce zero horizontal drift',
        () {
      const display = DisplayGeometry(
        id: 'primary',
        workArea: Rect.fromLTWH(0, 0, 1920, 1040),
        scaleFactor: 1.5,
      );
      final anchor = computeIslandAnchor(display);

      final firstStrip = computeIslandRect(
        anchor: anchor,
        width: kIslandWindowStripWidth,
        height: kIslandWindowStripHeight,
      );
      final firstAnnounce = computeIslandRect(
        anchor: anchor,
        width: kIslandWindowAnnounceWidth,
        height: kIslandWindowAnnounceHeight,
      );
      final firstHover = computeIslandRect(
        anchor: anchor,
        width: kIslandWindowHoverWidth,
        height: kIslandWindowHoverHeight,
      );
      final firstCard = computeIslandRect(
        anchor: anchor,
        width: kIslandWindowCardWidth,
        height: kIslandWindowCardHeight,
      );

      for (var i = 0; i < 50; i++) {
        final announce = computeIslandRect(
          anchor: anchor,
          width: kIslandWindowAnnounceWidth,
          height: kIslandWindowAnnounceHeight,
        );
        final hover = computeIslandRect(
          anchor: anchor,
          width: kIslandWindowHoverWidth,
          height: kIslandWindowHoverHeight,
        );
        final card = computeIslandRect(
          anchor: anchor,
          width: kIslandWindowCardWidth,
          height: kIslandWindowCardHeight,
        );
        final strip = computeIslandRect(
          anchor: anchor,
          width: kIslandWindowStripWidth,
          height: kIslandWindowStripHeight,
        );

        expect(announce, firstAnnounce);
        expect(hover, firstHover);
        expect(card, firstCard);
        expect(strip, firstStrip);
        expect((strip.center.dx - anchor.centerX).abs(), lessThanOrEqualTo(0.5));
        expect(
          (announce.center.dx - anchor.centerX).abs(),
          lessThanOrEqualTo(0.5),
        );
      }
    });
  });

  group('multi-monitor display selection and clamping', () {
    const leftMonitor = DisplayGeometry(
      id: 'display-left',
      workArea: Rect.fromLTWH(-1920, 0, 1920, 1040),
      scaleFactor: 1.0,
    );
    const primaryMonitor = DisplayGeometry(
      id: 'display-primary',
      workArea: Rect.fromLTWH(64, 48, 2496, 1392), // left + top taskbar offset
      scaleFactor: 1.5,
    );
    const rightMonitor = DisplayGeometry(
      id: 'display-right',
      workArea: Rect.fromLTWH(2560, 0, 1920, 1040),
      scaleFactor: 1.0,
    );
    const allDisplays = [leftMonitor, primaryMonitor, rightMonitor];

    test('anchors accurately on negative-coordinate left monitor', () {
      final target = resolveTargetDisplay(
        displays: allDisplays,
        primary: primaryMonitor,
        preferredBounds: const Rect.fromLTWH(-1500, 120, 1180, 760),
        cursorPoint: const Offset(1000, 500),
      );
      expect(target.id, leftMonitor.id);

      final anchor = computeIslandAnchor(target);
      expect(anchor.centerX, -960);
      expect(anchor.topY, 0);

      final rect = computeIslandRect(
        anchor: anchor,
        width: kIslandWindowAnnounceWidth,
        height: kIslandWindowAnnounceHeight,
      );
      expect(rect.left, -960 - kIslandWindowAnnounceWidth / 2);
      expect(rect.top, 0);
      expect(rect.right, lessThanOrEqualTo(leftMonitor.workArea.right));
    });

    test('does not bleed across taskbar offset into adjacent monitor', () {
      // Point near left edge of rightMonitor must hit rightMonitor,
      // not primaryMonitor despite primaryMonitor having left taskbar offset.
      final hitRight =
          selectDisplayForPoint(allDisplays, const Offset(2570, 500));
      expect(hitRight?.id, rightMonitor.id);

      // Point on primaryMonitor's top taskbar (outside workArea) falls back
      // to nearest display (primaryMonitor), not left/right monitors.
      final hitTopTaskbar =
          selectDisplayForPoint(allDisplays, const Offset(1200, 12));
      expect(hitTopTaskbar?.id, primaryMonitor.id);
    });

    test('keeps island locked on its monitor even when cursor moves away', () {
      final locked = resolveTargetDisplay(
        displays: allDisplays,
        primary: primaryMonitor,
        lockedDisplayId: rightMonitor.id,
        cursorPoint: const Offset(-500, 300),
      );
      expect(locked.id, rightMonitor.id);
    });

    test('falls back cleanly when locked monitor is unplugged', () {
      final remaining = [primaryMonitor];
      final fallback = resolveTargetDisplay(
        displays: remaining,
        primary: primaryMonitor,
        lockedDisplayId: leftMonitor.id,
        cursorPoint: const Offset(900, 400),
      );
      expect(fallback.id, primaryMonitor.id);

      final anchor = computeIslandAnchor(fallback);
      expect(anchor.topY, primaryMonitor.workArea.top);
      final rect = computeIslandRect(
        anchor: anchor,
        width: kIslandWindowCardWidth,
        height: kIslandWindowCardHeight,
      );
      expect(rect.left, greaterThanOrEqualTo(primaryMonitor.workArea.left));
      expect(rect.right, lessThanOrEqualTo(primaryMonitor.workArea.right));
      expect(rect.top, primaryMonitor.workArea.top);
    });

    test('clamps saved main window rect back into active monitor work area',
        () {
      const offscreenSaved = Rect.fromLTWH(-1600, 120, 1180, 760);
      final clamped =
          clampRectToWorkArea(offscreenSaved, primaryMonitor.workArea);
      expect(clamped.left, primaryMonitor.workArea.left);
      expect(clamped.top, 120);
      expect(clamped.width, 1180);
      expect(clamped.height, 760);
      expect(clamped.right, lessThanOrEqualTo(primaryMonitor.workArea.right));
      expect(clamped.bottom, lessThanOrEqualTo(primaryMonitor.workArea.bottom));
    });

    test('clamps island size safely on unusually narrow portrait display', () {
      const narrow = DisplayGeometry(
        id: 'portrait',
        workArea: Rect.fromLTWH(0, 0, 320, 600),
      );
      final anchor = computeIslandAnchor(narrow);
      final rect = computeIslandRect(
        anchor: anchor,
        width: kIslandWindowCardWidth,
        height: kIslandWindowCardHeight,
      );
      expect(rect.left, 0);
      expect(rect.width, 320);
      expect(rect.right, 320);
    });
  });
}
