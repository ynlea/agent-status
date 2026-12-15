import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:window_manager/window_manager.dart';

import 'desktop_platform.dart';
import 'island_geometry.dart';
import 'island_process_host.dart';

/// 主窗状态：正常前台 / 隐藏后台（无岛）/ 隐藏后台（独立灵动岛子进程运行）。
enum DesktopWindowMode { normal, hidden, island }

/// Windows 桌面主窗控制器（双进程独立窗口架构）。
///
/// 主窗始终保持标准 Win32 原生窗口样式，最大化、最小化与任务栏展开/收起全部
/// 走 Windows DWM 原生动画；屏顶灵动岛由绑定 Job Object 的独立子进程
/// (`qingya.exe --island`) 透明悬浮窗承载，两者彻底解耦，不再对主窗做原地变形、
/// 隐藏任务栏或创建任务栏替身窗口。
class QingyaWindowController with WindowListener {
  QingyaWindowController._();

  static final QingyaWindowController instance = QingyaWindowController._();

  static const MethodChannel _geometryChannel =
      MethodChannel('qingya/window_geometry');

  DesktopWindowMode _mode = DesktopWindowMode.normal;
  DesktopWindowMode _desiredMode = DesktopWindowMode.normal;
  bool _ready = false;
  bool _focused = true;
  bool _maximized = false;
  bool _exitRequested = false;
  bool _transitioning = false;
  bool _islandPreferred = true;
  bool _geometryHandlerBound = false;
  String _lastMonitorDevice = '';

  /// 每次显式请求显示主窗时递增，用于立即作废排队中的延迟关窗/隐藏请求。
  int _showSeq = 0;

  final _modeController = StreamController<DesktopWindowMode>.broadcast();
  final _focusController = StreamController<bool>.broadcast();
  final _maximizedController = StreamController<bool>.broadcast();
  final _closeRequested = StreamController<int>.broadcast();

  Color _windowBg = const Color(0xFFF7F7F8);
  Brightness _brightness = Brightness.light;

  DesktopWindowMode get mode => _mode;
  Stream<DesktopWindowMode> get modeStream => _modeController.stream;
  Stream<bool> get focusStream => _focusController.stream;
  Stream<bool> get maximizedStream => _maximizedController.stream;
  Stream<int> get closeRequested => _closeRequested.stream;
  bool get isReady => _ready;
  bool get isFocused => _focused;
  bool get isBackground =>
      _mode == DesktopWindowMode.hidden || _mode == DesktopWindowMode.island;
  bool get isBackgroundDesired => _desiredMode != DesktopWindowMode.normal;
  int get showIntentSeq => _showSeq;

  /// 主窗口是否正处于可见且获得焦点的前台状态（用于原生通知前台免打扰）。
  bool get isMainWindowForeground =>
      _mode == DesktopWindowMode.normal && _focused;

  /// 最近一次原生层回报的主窗所在显示器设备名（如 `\\.\DISPLAY1`），用于子进程岛锚定同屏。
  String get lastMonitorDevice => _lastMonitorDevice;

  /// 同步“退后台时是否展示独立灵动岛”偏好，供系统任务栏直接最小化时即时判定状态。
  void setIslandPreferred(bool enabled) {
    _islandPreferred = enabled;
    if (isBackground && !_exitRequested) {
      final next =
          enabled ? DesktopWindowMode.island : DesktopWindowMode.hidden;
      _desiredMode = next;
      _setMode(next);
    }
  }

  /// 同步主窗主题底色与暗色标题栏属性，消除缩放/最大化瞬间的底色闪烁。
  Future<void> syncThemeBrightness(
    Brightness brightness, {
    Color? backgroundColor,
  }) async {
    final nextColor = backgroundColor ??
        (brightness == Brightness.dark
            ? const Color(0xFF131314)
            : const Color(0xFFF7F7F8));
    if (_windowBg == nextColor && _brightness == brightness) return;
    _windowBg = nextColor;
    _brightness = brightness;
    if (!isQingyaDesktop || !_ready) return;
    final nativeOk = await _nativeSetThemeBackground(
      color: nextColor,
      dark: brightness == Brightness.dark,
    );
    if (!nativeOk) {
      try {
        await windowManager.setBackgroundColor(nextColor);
      } catch (_) {}
    }
  }

  @visibleForTesting
  void resetForTest({
    bool ready = false,
    DesktopWindowMode mode = DesktopWindowMode.normal,
    bool islandPreferred = true,
  }) {
    _ready = ready;
    _mode = mode;
    _desiredMode = mode;
    _focused = mode == DesktopWindowMode.normal;
    _maximized = false;
    _exitRequested = false;
    _transitioning = false;
    _islandPreferred = islandPreferred;
    _lastMonitorDevice = '';
    _showSeq = 0;
  }

  @visibleForTesting
  void setFocusedForTest(bool focused) {
    _setFocused(focused && _mode == DesktopWindowMode.normal);
  }

  void _ensureGeometryCallbackBound() {
    if (_geometryHandlerBound) return;
    _geometryHandlerBound = true;
    _geometryChannel.setMethodCallHandler(_handleNativeGeometryCallback);
  }

  Future<dynamic> _handleNativeGeometryCallback(MethodCall call) async {
    switch (call.method) {
      case 'onMainVisibilityChanged':
        final args = call.arguments as Map<Object?, Object?>?;
        final visible = args?['visible'] == true;
        final maximized = args?['maximized'] == true;
        final monitorDevice = '${args?['monitorDevice'] ?? ''}'.trim();
        if (monitorDevice.isNotEmpty) {
          _lastMonitorDevice = monitorDevice;
        }
        if (visible) {
          _desiredMode = DesktopWindowMode.normal;
          _showSeq++;
          _setMaximizedCached(maximized);
          _setMode(DesktopWindowMode.normal);
          _setFocused(true);
        } else if (!_exitRequested) {
          _setFocused(false);
          final bgMode = _islandPreferred
              ? DesktopWindowMode.island
              : DesktopWindowMode.hidden;
          _desiredMode = bgMode;
          _setMode(bgMode);
        }
        return true;

      case 'onMainMaximizedChanged':
        final args = call.arguments as Map<Object?, Object?>?;
        _setMaximizedCached(args?['maximized'] == true);
        return true;

      default:
        return null;
    }
  }

  @visibleForTesting
  Future<dynamic> handleGeometryCallbackForTest(MethodCall call) =>
      _handleNativeGeometryCallback(call);

  // ---------------------------------------------------------------------------
  // Win32 原生通道封装
  // ---------------------------------------------------------------------------

  Future<({bool minimized, bool maximized, bool visible, bool focused})?>
      _nativeGetWindowState() async {
    try {
      final raw = await _geometryChannel
          .invokeMapMethod<String, dynamic>('getWindowState');
      if (raw == null) return null;
      return (
        minimized: raw['minimized'] == true,
        maximized: raw['maximized'] == true,
        visible: raw['visible'] == true,
        focused: raw['focused'] == true,
      );
    } catch (_) {
      return null;
    }
  }

  Future<bool> _nativeSetThemeBackground({
    required Color color,
    required bool dark,
  }) async {
    try {
      final res = await _geometryChannel.invokeMethod<bool>(
        'setThemeBackground',
        <String, Object>{
          'argb': color.toARGB32(),
          'dark': dark,
        },
      );
      return res == true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _nativeMinimizeWindow() async {
    try {
      final res = await _geometryChannel.invokeMethod<bool>('minimizeWindow');
      return res == true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _nativeHideWindow() async {
    try {
      final res = await _geometryChannel.invokeMethod<bool>('hideWindow');
      return res == true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _nativeSetMaximized(bool maximized) async {
    try {
      final res = await _geometryChannel.invokeMethod<bool>(
        'setMaximized',
        <String, Object>{'maximized': maximized},
      );
      return res == true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _nativePresentMainWindow({
    required bool maximize,
    required bool preserveState,
  }) async {
    try {
      final res = await _geometryChannel.invokeMethod<bool>(
        'presentMainWindow',
        <String, Object>{
          'maximize': maximize,
          'preserveState': preserveState,
        },
      );
      return res == true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _nativeCenterOnActiveDisplay({
    required double width,
    required double height,
  }) async {
    try {
      final res = await _geometryChannel.invokeMethod<bool>(
        'centerOnActiveDisplay',
        <String, Object>{'width': width, 'height': height},
      );
      return res == true;
    } catch (_) {
      return false;
    }
  }

  /// 通知 Windows 原生层压缩进程堆并收缩工作集，用于主窗隐入托盘/释放页面后归还空闲内存。
  Future<void> trimMemory() async {
    if (!isQingyaDesktop || !_ready) return;
    try {
      await _geometryChannel.invokeMethod<bool>('trimMemory');
    } catch (_) {}
  }

  // ---------------------------------------------------------------------------
  // 主窗生命周期与原生动作
  // ---------------------------------------------------------------------------

  Future<void> init() async {
    if (!isQingyaDesktop || _ready) return;
    await windowManager.ensureInitialized();
    final options = const WindowOptions(
      size: Size(kDesktopDefaultWidth, kDesktopDefaultHeight),
      minimumSize: Size(kDesktopMinWidth, kDesktopMinHeight),
      center: false,
      skipTaskbar: false,
      titleBarStyle: TitleBarStyle.hidden,
      windowButtonVisibility: false,
      title: '轻芽',
    );
    await windowManager.waitUntilReadyToShow(options, () async {
      await windowManager.setPreventClose(true);
      await windowManager.setTitleBarStyle(
        TitleBarStyle.hidden,
        windowButtonVisibility: false,
      );
      await _nativeSetThemeBackground(
        color: _windowBg,
        dark: _brightness == Brightness.dark,
      );
      await windowManager.setSize(
        Size(
          kDesktopDefaultWidth.roundToDouble(),
          kDesktopDefaultHeight.roundToDouble(),
        ),
      );
      await _centerOnActiveDisplay(
        width: kDesktopDefaultWidth,
        height: kDesktopDefaultHeight,
      );
      await windowManager.show();
      await windowManager.focus();
      _setFocused(true);
    });
    windowManager.addListener(this);
    _ensureGeometryCallbackBound();
    _ready = true;
  }

  Future<bool> isMaximized() async {
    if (!isQingyaDesktop) return false;
    final native = await _nativeGetWindowState();
    if (native != null) {
      _setMaximizedCached(native.maximized);
      return native.maximized;
    }
    try {
      final m = await windowManager.isMaximized();
      _setMaximizedCached(m);
      return m;
    } catch (_) {
      return _maximized;
    }
  }

  /// 通过原生 WM_SYSCOMMAND 切换最大化/还原，完整保留 Windows DWM 缩放动画。
  Future<void> toggleMaximize() async {
    if (!isQingyaDesktop || !_ready) return;
    final currentlyMaximized = await isMaximized();
    final nativeOk = await _nativeSetMaximized(!currentlyMaximized);
    if (nativeOk) return;
    try {
      if (currentlyMaximized) {
        await windowManager.unmaximize();
      } else {
        await windowManager.maximize();
      }
    } catch (_) {}
  }

  /// 标题栏最小化按钮：走原生 SC_MINIMIZE 动画缩入任务栏，由原生层同步拉起独立灵动岛。
  Future<void> minimizeMain() async {
    if (!isQingyaDesktop || !_ready || _exitRequested) return;
    final nativeOk = await _nativeMinimizeWindow();
    if (!nativeOk) {
      try {
        await windowManager.minimize();
      } catch (_) {}
    }
  }

  /// 从任务栏、托盘、通知或灵动岛恢复主窗：一步原生恢复，无样式重拼、无界面重建。
  Future<void> showMain() async {
    if (!isQingyaDesktop || !_ready) return;
    _desiredMode = DesktopWindowMode.normal;
    _showSeq++;

    var wait = 0;
    while (_transitioning && wait < 40) {
      await Future<void>.delayed(const Duration(milliseconds: 15));
      wait++;
    }
    if (_transitioning || _desiredMode != DesktopWindowMode.normal) return;
    _transitioning = true;
    try {
      final presented = await _nativePresentMainWindow(
        maximize: false,
        preserveState: true,
      );
      if (!presented) {
        if (await windowManager.isMinimized()) {
          await windowManager.restore();
        }
        await windowManager.show();
        await windowManager.focus();
      }
      _setFocused(true);
      _setMode(DesktopWindowMode.normal);
    } catch (e, st) {
      debugPrint('[QingyaWindow] showMain failed: $e\n$st');
    } finally {
      _transitioning = false;
    }
  }

  /// 将主窗收起到后台：关闭按钮（keepTaskbar=false）隐入托盘，最小化（keepTaskbar=true）走系统最小化。
  Future<void> hideToBackground({
    required bool preferIsland,
    int? expectedShowSeq,
    bool keepTaskbar = false,
  }) async {
    if (!isQingyaDesktop || !_ready) return;
    if (expectedShowSeq != null && expectedShowSeq != _showSeq) return;
    final showSeq = expectedShowSeq ?? _showSeq;

    var wait = 0;
    while (_transitioning && wait < 40) {
      if (_showSeq != showSeq) return;
      await Future<void>.delayed(const Duration(milliseconds: 15));
      wait++;
    }
    if (_transitioning || _showSeq != showSeq) return;

    _islandPreferred = preferIsland;
    final targetMode =
        preferIsland ? DesktopWindowMode.island : DesktopWindowMode.hidden;
    _desiredMode = targetMode;
    _transitioning = true;
    try {
      if (_showSeq != showSeq || _desiredMode != targetMode) return;
      _setFocused(false);
      if (keepTaskbar) {
        final ok = await _nativeMinimizeWindow();
        if (!ok) {
          await windowManager.minimize();
        }
      } else {
        final ok = await _nativeHideWindow();
        if (!ok) {
          await windowManager.hide();
        }
      }
      if (_showSeq == showSeq && _desiredMode == targetMode) {
        _setMode(targetMode);
      }
    } catch (e, st) {
      debugPrint('[QingyaWindow] hideToBackground failed: $e\n$st');
    } finally {
      _transitioning = false;
    }
  }

  Future<void> quitApp() async {
    if (!isQingyaDesktop) return;
    _exitRequested = true;
    await IslandProcessHost.instance.shutdown();
    try {
      await windowManager.setPreventClose(false);
      await windowManager.destroy();
    } catch (e) {
      debugPrint('[QingyaWindow] destroy: $e');
    }
  }

  Future<void> _centerOnActiveDisplay({
    required double width,
    required double height,
  }) async {
    final nativeOk = await _nativeCenterOnActiveDisplay(
      width: width,
      height: height,
    );
    if (nativeOk) return;
    try {
      final rawPrimary = await screenRetriever.getPrimaryDisplay();
      final primary = _toGeometry(rawPrimary);
      var all = <DisplayGeometry>[primary];
      Offset? cursor;
      try {
        final rawAll = await screenRetriever.getAllDisplays();
        if (rawAll.isNotEmpty) {
          all = rawAll.map(_toGeometry).toList(growable: false);
        }
        cursor = await screenRetriever.getCursorScreenPoint();
      } catch (_) {}
      final display = resolveTargetDisplay(
        displays: all,
        primary: primary,
        cursorPoint: cursor,
      );
      final work = display.workArea;
      final x = (work.left + (work.width - width) / 2).roundToDouble();
      final y = (work.top + (work.height - height) / 2).roundToDouble();
      await windowManager.setPosition(Offset(x, y));
    } catch (e) {
      debugPrint('[QingyaWindow] center on display: $e');
    }
  }

  DisplayGeometry _toGeometry(Display d) {
    final origin = d.visiblePosition ?? Offset.zero;
    final visibleSize = d.visibleSize ?? d.size;
    final scale = (d.scaleFactor ?? 1.0).toDouble();
    return DisplayGeometry(
      id: d.id,
      workArea: Rect.fromLTWH(
        origin.dx,
        origin.dy,
        visibleSize.width,
        visibleSize.height,
      ),
      scaleFactor: scale > 0 ? scale : 1.0,
    );
  }

  void _setMode(DesktopWindowMode next) {
    if (_mode == next) return;
    _mode = next;
    if (next != DesktopWindowMode.normal) {
      _setFocused(false);
    }
    if (!_modeController.isClosed) {
      _modeController.add(next);
    }
  }

  void _setFocused(bool next) {
    if (_focused == next) return;
    _focused = next;
    if (!_focusController.isClosed) {
      _focusController.add(next);
    }
  }

  void _setMaximizedCached(bool next) {
    if (_maximized == next) return;
    _maximized = next;
    if (!_maximizedController.isClosed) {
      _maximizedController.add(next);
    }
  }

  // ---------------------------------------------------------------------------
  // WindowListener 回调（不再拦截最小化或高频轮询 move/resize）
  // ---------------------------------------------------------------------------

  @override
  void onWindowFocus() {
    if (_mode == DesktopWindowMode.normal) {
      _setFocused(true);
    }
  }

  @override
  void onWindowBlur() {
    _setFocused(false);
  }

  @override
  void onWindowClose() {
    if (_exitRequested) return;
    if (_mode != DesktopWindowMode.normal ||
        _desiredMode != DesktopWindowMode.normal) {
      return;
    }
    if (!_closeRequested.isClosed) {
      _closeRequested.add(_showSeq);
    }
  }

  @override
  void onWindowMinimize() {
    if (_exitRequested) return;
    _setFocused(false);
    final bgMode = _islandPreferred
        ? DesktopWindowMode.island
        : DesktopWindowMode.hidden;
    _desiredMode = bgMode;
    _setMode(bgMode);
  }

  @override
  void onWindowRestore() {
    if (_exitRequested) return;
    _desiredMode = DesktopWindowMode.normal;
    _setMode(DesktopWindowMode.normal);
  }

  @override
  void onWindowMaximize() {
    _setMaximizedCached(true);
  }

  @override
  void onWindowUnmaximize() {
    _setMaximizedCached(false);
  }

  Future<void> dispose() async {
    if (_ready) {
      windowManager.removeListener(this);
    }
    if (_geometryHandlerBound) {
      _geometryChannel.setMethodCallHandler(null);
      _geometryHandlerBound = false;
    }
    await _modeController.close();
    await _maximizedController.close();
    await _closeRequested.close();
  }
}
