import 'dart:async';
import 'dart:ui';

enum DesktopWindowMode { normal, hidden, island }

/// Web / 非 IO 平台的窗口控制器空实现。
class QingyaWindowController {
  QingyaWindowController._();

  static final QingyaWindowController instance = QingyaWindowController._();

  DesktopWindowMode get mode => DesktopWindowMode.normal;
  Stream<DesktopWindowMode> get modeStream => const Stream.empty();
  Stream<bool> get focusStream => const Stream.empty();
  Stream<bool> get maximizedStream => const Stream.empty();
  Stream<int> get closeRequested => const Stream.empty();
  bool get isReady => false;
  bool get isFocused => true;
  bool get isBackground => false;
  bool get isBackgroundDesired => false;
  int get showIntentSeq => 0;
  bool get isMainWindowForeground => false;
  String get lastMonitorDevice => '';

  void setIslandPreferred(bool enabled) {}
  Future<void> trimMemory() async {}
  Future<void> syncThemeBrightness(
    Brightness brightness, {
    Color? backgroundColor,
  }) async {}
  Future<void> init() async {}
  Future<void> showMain() async {}
  Future<void> minimizeMain() async {}
  Future<void> hideToBackground({
    required bool preferIsland,
    int? expectedShowSeq,
    bool keepTaskbar = false,
  }) async {}
  Future<bool> isMaximized() async => false;
  Future<void> toggleMaximize() async {}
  Future<void> quitApp() async {}
  Future<void> dispose() async {}
}
