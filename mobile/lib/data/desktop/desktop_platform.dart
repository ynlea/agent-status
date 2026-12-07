import 'package:flutter/foundation.dart';

/// 产品目标为 Windows 桌面；非桌面平台（含 Web）全部关闭原生壳层能力。
bool get isQingyaDesktop {
  if (kIsWeb) return false;
  return defaultTargetPlatform == TargetPlatform.windows;
}

/// 支持桌面内置监测端托管的平台（Windows 与 Linux，不含 macOS/Web/移动端）。
bool get isDesktopMonitorSupported {
  if (kIsWeb) return false;
  return defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.linux;
}

/// 支持桌面展示插件（桌宠 / 本地推送等）的平台。
bool get isDesktopPresenterSupported =>
    isQingyaDesktop || isDesktopMonitorSupported;

/// 主从分栏断点：内容区宽度（逻辑像素）。
const double kDesktopMasterDetailBreakpoint = 900;

/// 默认主窗尺寸。
const double kDesktopDefaultWidth = 1180;
const double kDesktopDefaultHeight = 760;
const double kDesktopMinWidth = 920;
const double kDesktopMinHeight = 620;

/// 用量页桌面内容最大宽。
const double kDesktopUsageMaxWidth = 1120;

/// 灵动岛视觉尺寸：极简贴顶细条 + 悬停胶囊 + 播报卡片 + 迷你指挥面板。
const double kIslandStripWidth = 96;
const double kIslandStripHeight = 10;
const double kIslandHoverWidth = 336;
const double kIslandHoverHeight = 40;
const double kIslandCardWidth = 380;
const double kIslandCardHeightEmpty = 176;
const double kIslandCardHeightList = 316;
/// 通知播报：精致胶囊卡片，边缘柔和提示 + 底部进度细线。
const double kIslandAnnounceWidth = 372;
const double kIslandAnnounceHeight = 56;
/// 播报展示总时长（溢出才滚 + 停留）。
const int kIslandAnnounceSeconds = 10;

/// 关窗后岛 HWND 贴内容：细条紧贴屏顶不遮挡标签栏，展开态预留阴影空间避免裁切。
const double kIslandWindowPad = 10;
const double kIslandStripWindowPadH = 6;
const double kIslandStripWindowPadV = 4;
const double kIslandWindowStripWidth =
    kIslandStripWidth + kIslandStripWindowPadH * 2;
const double kIslandWindowStripHeight =
    kIslandStripHeight + kIslandStripWindowPadV * 2;
const double kIslandWindowHoverWidth = kIslandHoverWidth + kIslandWindowPad * 2;
const double kIslandWindowHoverHeight = kIslandHoverHeight + 16;
const double kIslandWindowAnnounceWidth =
    kIslandAnnounceWidth + kIslandWindowPad * 2;
const double kIslandWindowAnnounceHeight = kIslandAnnounceHeight + 16;
const double kIslandWindowCardWidth = kIslandCardWidth + kIslandWindowPad * 2;
const double kIslandWindowCardHeight = kIslandCardHeightList + 16;

/// 兼容旧命名（默认细条画布）。
const double kIslandWindowWidth = kIslandWindowStripWidth;
const double kIslandWindowHeight = kIslandWindowStripHeight;

const double kIslandTopGap = 0;

/// 岛形态 UI 形变：单一短动画，避免与 HWND 双重动画打架。
const int kIslandExpandMs = 220;
const int kIslandCollapseMs = 180;
const int kIslandCardExpandMs = 260;
const int kIslandCardCollapseMs = 220;
/// HWND 在 UI 收起动画结束后再缩，避免裁切。
const int kIslandHwndShrinkDelayMs = 200;

/// 兼容旧命名。
const double kIslandCapsuleWidth = kIslandHoverWidth;
const double kIslandCapsuleHeight = kIslandHoverHeight;
const double kIslandExpandedWidth = kIslandCardWidth;
const double kIslandExpandedHeight = kIslandCardHeightList;

/// 逻辑像素对齐到整数，减轻高分屏错位。
double islandSnap(double v) => v.roundToDouble();
