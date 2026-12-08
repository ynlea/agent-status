import 'dart:async';

import 'package:flutter/foundation.dart';

import 'desktop_platform.dart';

enum DesktopWindowMode { normal, hidden, island }

/// Web / 非 IO 平台的窗口控制器空实现。
class QingyaWindowController {
  QingyaWindowController._();

  static final QingyaWindowController instance = QingyaWindowController._();

  DesktopWindowMode get mode => DesktopWindowMode.normal;
  Stream<DesktopWindowMode> get modeStream => const Stream.empty();
  Stream<int> get closeRequested => const Stream.empty();
  bool get isReady => false;
  bool get isBackground => false;
  bool get isBackgroundDesired => false;
  bool get keepTaskbarInBackground => false;
  int get showIntentSeq => 0;
  bool get isMainWindowForeground => false;

  bool takePendingKeepTaskbar() => false;
  Future<void> syncThemeBrightness(Brightness brightness) async {}
  Future<void> init() async {}
  Future<void> showMain() async {}
  Future<void> hideToBackground({
    required bool preferIsland,
    int? expectedShowSeq,
    bool keepTaskbar = false,
  }) async {}
  Future<void> enterIslandMode({
    double width = kIslandWindowWidth,
    double height = kIslandWindowHeight,
  }) async {}
  Future<void> resizeIsland({
    required double width,
    required double height,
  }) async {}
  Future<void> hideCompletely() async {}
  Future<bool> isMaximized() async => false;
  Future<void> toggleMaximize() async {}
  Future<void> quitApp() async {}
  void requestHideToBackground({bool keepTaskbar = true}) {}
  Future<void> dispose() async {}
}
