import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:window_manager/window_manager.dart';

import 'desktop_platform.dart';
import 'island_geometry.dart';

/// 主窗：正常 / 隐藏 / 关窗后变形为岛。
enum DesktopWindowMode { normal, hidden, island }

/// Windows 主窗控制（单窗方案）。
///
/// 定位优先通过 Win32 原生通道 `qingya/window_geometry` 按目标显示器真实物理
/// 工作区与该屏独立 DPI 一步落位（同时解除岛模式下系统最小追踪宽度限制并接管
/// `WM_DPICHANGED`），根除反复展开收起向右漂移与多屏混缩错位；非原生通道环境
/// 回退至固定绝对锚点纯 Dart 定位。
class QingyaWindowController with WindowListener {
  QingyaWindowController._();

  static final QingyaWindowController instance = QingyaWindowController._();

  static const MethodChannel _geometryChannel =
      MethodChannel('qingya/window_geometry');

  DesktopWindowMode _mode = DesktopWindowMode.normal;
  DesktopWindowMode _desiredMode = DesktopWindowMode.normal;
  bool _ready = false;
  bool _focused = false;
  bool _exitRequested = false;
  bool _transitioning = false;
  bool _redirectingMinimize = false;
  bool _keepTaskbarInBackground = false;
  bool _pendingKeepTaskbar = false;
  bool _geometryHandlerBound = false;

  /// 每次显式请求显示主窗时递增，用于立即作废所有排队或进行中的退后台/进岛/最小化重定向。
  int _showSeq = 0;
  final _modeController = StreamController<DesktopWindowMode>.broadcast();
  final _closeRequested = StreamController<int>.broadcast();

  /// 关窗/进岛前记住的主窗几何，再打开时还原（Dart 兜底用）。
  Offset? _savedPosition;
  Size? _savedSize;
  bool _savedMaximized = false;

  /// 纯 Dart 回退路径下的灵动岛固定锚点（进岛时锁定显示器与中轴，绝不迭代反读）。
  IslandAnchor? _islandAnchor;

  /// 主窗实色背景，随深浅主题同步，避免深色模式恢复主窗时闪白。
  Color _windowBg = const Color(0xFFF6F5F2);

  Future<void> syncThemeBrightness(Brightness brightness) async {
    final next = brightness == Brightness.dark
        ? const Color(0xFF111113)
        : const Color(0xFFF6F5F2);
    if (_windowBg == next) return;
    _windowBg = next;
    if (!isQingyaDesktop || !_ready || _mode != DesktopWindowMode.normal) {
      return;
    }
    try {
      await windowManager.setBackgroundColor(_windowBg);
    } catch (_) {}
  }

  DesktopWindowMode get mode => _mode;
  Stream<DesktopWindowMode> get modeStream => _modeController.stream;
  Stream<int> get closeRequested => _closeRequested.stream;
  bool get isReady => _ready;
  bool get isBackground =>
      _mode == DesktopWindowMode.hidden || _mode == DesktopWindowMode.island;
  bool get isBackgroundDesired => _desiredMode != DesktopWindowMode.normal;
  bool get keepTaskbarInBackground => _keepTaskbarInBackground;
  int get showIntentSeq => _showSeq;

  /// 消费最近一次退后台请求是否保留任务栏图标（最小化=true，关闭=false）。
  bool takePendingKeepTaskbar() {
    final keep = _pendingKeepTaskbar;
    _pendingKeepTaskbar = false;
    return keep;
  }

  /// 主窗口是否正处于可见且获得焦点的前台状态（用于原生通知前台免打扰）。
  bool get isMainWindowForeground => _mode == DesktopWindowMode.normal && _focused;

  @visibleForTesting
  void resetForTest({
    bool ready = false,
    DesktopWindowMode mode = DesktopWindowMode.normal,
  }) {
    _ready = ready;
    _mode = mode;
    _desiredMode = mode;
    _focused = mode == DesktopWindowMode.normal;
    _exitRequested = false;
    _transitioning = false;
    _redirectingMinimize = false;
    _keepTaskbarInBackground = false;
    _pendingKeepTaskbar = false;
    _showSeq = 0;
    _savedPosition = null;
    _savedSize = null;
    _savedMaximized = false;
    _islandAnchor = null;
  }

  void _ensureGeometryCallbackBound() {
    if (_geometryHandlerBound) return;
    _geometryHandlerBound = true;
    _geometryChannel.setMethodCallHandler(_handleNativeGeometryCallback);
  }

  Future<dynamic> _handleNativeGeometryCallback(MethodCall call) async {
    switch (call.method) {
      case 'onTaskbarRestoreRequested':
        unawaited(showMain());
        return true;
      case 'onTaskbarProxyClosed':
        _keepTaskbarInBackground = false;
        return true;
      default:
        return null;
    }
  }

  @visibleForTesting
  Future<dynamic> handleGeometryCallbackForTest(MethodCall call) =>
      _handleNativeGeometryCallback(call);

  // ---------------------------------------------------------------------------
  // Win32 原生几何通道封装（缺失或调用失败时返回 null/false，自动无缝降级）
  // ---------------------------------------------------------------------------

  Future<({bool minimized, bool maximized, bool visible})?>
      _nativeGetWindowState() async {
    try {
      final raw = await _geometryChannel
          .invokeMapMethod<String, dynamic>('getWindowState');
      if (raw == null) return null;
      return (
        minimized: raw['minimized'] == true,
        maximized: raw['maximized'] == true,
        visible: raw['visible'] == true,
      );
    } catch (_) {
      return null;
    }
  }

  Future<bool> _isWindowMinimized() async {
    final native = await _nativeGetWindowState();
    if (native != null) return native.minimized;
    try {
      return await windowManager.isMinimized();
    } catch (_) {
      return false;
    }
  }

  Future<bool> _isWindowMaximized() async {
    final native = await _nativeGetWindowState();
    if (native != null) return native.maximized;
    try {
      return await windowManager.isMaximized();
    } catch (_) {
      return false;
    }
  }

  Future<bool> isMaximized() async {
    if (!isQingyaDesktop) return false;
    return _isWindowMaximized();
  }

  Future<void> toggleMaximize() async {
    if (!isQingyaDesktop || !_ready) return;
    final currentlyMaximized = await _isWindowMaximized();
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

  Future<bool> _nativeUnminimizeWindow() async {
    try {
      final res =
          await _geometryChannel.invokeMethod<bool>('unminimizeWindow');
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

  Future<bool> _nativeCaptureMainBounds() async {
    try {
      final res =
          await _geometryChannel.invokeMethod<bool>('captureMainBounds');
      return res == true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _nativePositionIsland({
    required double width,
    required double height,
    required bool lockMonitor,
    bool ensureVisible = false,
  }) async {
    try {
      final res = await _geometryChannel.invokeMethod<bool>(
        'positionIsland',
        <String, Object>{
          'width': width,
          'height': height,
          'lockMonitor': lockMonitor,
          'ensureVisible': ensureVisible,
        },
      );
      return res == true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _nativeSetIslandMode(
    bool enabled, {
    bool? keepTaskbar,
  }) async {
    try {
      final args = <String, Object>{'enabled': enabled};
      if (keepTaskbar != null) {
        args['keepTaskbar'] = keepTaskbar;
      }
      final res = await _geometryChannel.invokeMethod<bool>(
        'setIslandMode',
        args,
      );
      return res == true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _nativeSetTaskbarProxy(bool visible) async {
    try {
      final res = await _geometryChannel.invokeMethod<bool>(
        'setTaskbarProxy',
        <String, Object>{'visible': visible},
      );
      return res == true;
    } catch (_) {
      return false;
    }
  }

  Future<({bool restored, bool maximized})?> _nativeRestoreMainBounds({
    required bool fromIsland,
  }) async {
    try {
      final raw = await _geometryChannel.invokeMapMethod<String, dynamic>(
        'restoreMainBounds',
        <String, Object>{
          'defaultWidth': kDesktopDefaultWidth,
          'defaultHeight': kDesktopDefaultHeight,
          'minWidth': kDesktopMinWidth,
          'minHeight': kDesktopMinHeight,
          'fromIsland': fromIsland,
        },
      );
      if (raw == null) return null;
      return (
        restored: raw['restored'] == true,
        maximized: raw['maximized'] == true,
      );
    } catch (_) {
      return null;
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

  // ---------------------------------------------------------------------------
  // 生命周期与主窗/灵动岛模式切换
  // ---------------------------------------------------------------------------

  Future<void> init() async {
    if (!isQingyaDesktop || _ready) return;
    await windowManager.ensureInitialized();
    // 主窗用实色底，避免透明 + 缩放导致偶发全黑
    final bg = _windowBg;
    final options = WindowOptions(
      size: const Size(kDesktopDefaultWidth, kDesktopDefaultHeight),
      minimumSize: const Size(kDesktopMinWidth, kDesktopMinHeight),
      // 不用系统跨虚拟桌面居中，改为落在当前显示器
      center: false,
      backgroundColor: bg,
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
      await windowManager.setBackgroundColor(bg);
      await _setSnappedSize(kDesktopDefaultWidth, kDesktopDefaultHeight);
      // 落在当前光标所在显示器中心，避免跨双屏虚拟桌面居中
      await _centerOnActiveDisplay(
        width: kDesktopDefaultWidth,
        height: kDesktopDefaultHeight,
      );
      await windowManager.show();
      await windowManager.focus();
      _focused = true;
      await _rememberMainBounds();
    });
    windowManager.addListener(this);
    _ensureGeometryCallbackBound();
    _ready = true;
  }

  Future<void> _setSnappedSize(double width, double height) async {
    await windowManager.setSize(
      Size(width.roundToDouble(), height.roundToDouble()),
    );
  }

  Future<void> _rememberMainBounds() async {
    // 不要让岛形态的尺寸和最大化状态覆盖主窗记忆。
    if (_mode == DesktopWindowMode.island) return;
    await _nativeCaptureMainBounds();
    try {
      final size = await windowManager.getSize();
      final pos = await windowManager.getPosition();
      if (_mode == DesktopWindowMode.island) return;
      if (size.width < kDesktopMinWidth * 0.5 ||
          size.height < kDesktopMinHeight * 0.5) {
        return;
      }
      final maximized = await _isWindowMaximized();
      if (_mode == DesktopWindowMode.island) return;
      _savedMaximized = maximized;
      if (!maximized) {
        _savedSize =
            Size(size.width.roundToDouble(), size.height.roundToDouble());
        _savedPosition =
            Offset(pos.dx.roundToDouble(), pos.dy.roundToDouble());
      }
    } catch (e) {
      debugPrint('[QingyaWindow] remember bounds: $e');
    }
  }

  /// 从托盘/岛恢复主窗（瞬时切换，无几何动画）。
  Future<void> showMain() async {
    if (!isQingyaDesktop || !_ready) return;
    // 立刻声明显示主窗意图并推进代次，作废所有排队或进行中的隐藏/进岛/最小化重定向。
    _desiredMode = DesktopWindowMode.normal;
    _showSeq++;
    _redirectingMinimize = false;
    _keepTaskbarInBackground = false;
    _pendingKeepTaskbar = false;

    var wait = 0;
    while (_transitioning && wait < 80) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      wait++;
    }
    if (_transitioning) return;
    if (_desiredMode != DesktopWindowMode.normal) return;
    _transitioning = true;
    try {
      // 已处于主窗模式（例如最小化到任务栏或被其他窗口遮挡）：直接原样拉起，避免闪烁。
      if (_mode == DesktopWindowMode.normal) {
        await windowManager.setSkipTaskbar(false);
        final presented = await _nativePresentMainWindow(
          maximize: false,
          preserveState: true,
        );
        if (!presented) {
          if (await _isWindowMinimized()) {
            await windowManager.restore();
          }
          await windowManager.show();
          await windowManager.focus();
          await _nativeSetTaskbarProxy(false);
        }
        _focused = true;
        return;
      }

      final fromIsland = _mode == DesktopWindowMode.island;
      _islandAnchor = null;
      await _nativeSetIslandMode(false);
      await windowManager.setBackgroundColor(_windowBg);
      await _restoreNormalChromeProps(restoreTaskbar: false);

      final nativeResult =
          await _nativeRestoreMainBounds(fromIsland: fromIsland);
      final shouldMaximize =
          nativeResult != null ? nativeResult.maximized : _savedMaximized;
      if (nativeResult == null || !nativeResult.restored) {
        if (await _isWindowMinimized()) {
          await windowManager.restore();
        }
        final target = await _targetMainRect();
        try {
          await windowManager.setBounds(target);
        } catch (_) {}
      }

      _setMode(DesktopWindowMode.normal);
      await windowManager.setSkipTaskbar(false);
      await windowManager.setBackgroundColor(_windowBg);

      final presented = await _nativePresentMainWindow(
        maximize: shouldMaximize,
        preserveState: false,
      );
      if (!presented) {
        if (shouldMaximize && !(await _isWindowMaximized())) {
          try {
            await windowManager.maximize();
          } catch (_) {}
        }
        if (await _isWindowMinimized()) {
          await windowManager.restore();
        }
        await windowManager.show();
        await windowManager.focus();
        await _nativeSetTaskbarProxy(false);
      }
      _focused = true;
    } catch (e, st) {
      debugPrint('[QingyaWindow] showMain failed: $e\n$st');
      _setMode(DesktopWindowMode.normal);
      await _nativeSetIslandMode(false);
      await _nativeSetTaskbarProxy(false);
      try {
        await _restoreNormalChromeProps(restoreTaskbar: true);
        await windowManager.setBackgroundColor(_windowBg);
        await windowManager.setMinimumSize(
          const Size(kDesktopMinWidth, kDesktopMinHeight),
        );
        await _setSnappedSize(kDesktopDefaultWidth, kDesktopDefaultHeight);
        await _centerOnActiveDisplay(
          width: kDesktopDefaultWidth,
          height: kDesktopDefaultHeight,
        );
        final presented = await _nativePresentMainWindow(
          maximize: false,
          preserveState: false,
        );
        if (!presented) {
          if (await _isWindowMinimized()) {
            await windowManager.restore();
          }
          await windowManager.show();
          await windowManager.focus();
        }
      } catch (e2) {
        debugPrint('[QingyaWindow] showMain fallback: $e2');
      }
    } finally {
      _transitioning = false;
    }
  }

  Future<void> hideToBackground({
    required bool preferIsland,
    int? expectedShowSeq,
    bool keepTaskbar = false,
  }) async {
    if (!isQingyaDesktop || !_ready) return;
    if (expectedShowSeq != null && expectedShowSeq != _showSeq) return;
    final showSeq = expectedShowSeq ?? _showSeq;

    var wait = 0;
    while (_transitioning && wait < 80) {
      if (_showSeq != showSeq) return;
      await Future<void>.delayed(const Duration(milliseconds: 25));
      wait++;
    }
    if (_transitioning || _showSeq != showSeq) return;

    _desiredMode =
        preferIsland ? DesktopWindowMode.island : DesktopWindowMode.hidden;
    _keepTaskbarInBackground = keepTaskbar;

    // 已在岛模式：同步任务栏代理状态并落到目标尺寸，避免细条停留在错误 HWND 上被压扁。
    if (_mode == DesktopWindowMode.island) {
      await _nativeSetTaskbarProxy(keepTaskbar);
      if (preferIsland) {
        await _enterIslandModeInternal(
          expectedShowSeq: showSeq,
          keepTaskbar: keepTaskbar,
        );
      }
      return;
    }
    if (preferIsland) {
      await _enterIslandModeInternal(
        expectedShowSeq: showSeq,
        keepTaskbar: keepTaskbar,
      );
    } else {
      if (_transitioning ||
          _showSeq != showSeq ||
          _desiredMode != DesktopWindowMode.hidden) {
        return;
      }
      _transitioning = true;
      try {
        if (_showSeq != showSeq || _desiredMode != DesktopWindowMode.hidden) {
          return;
        }
        if (_mode == DesktopWindowMode.normal) {
          await _rememberMainBounds();
          if (_showSeq != showSeq || _desiredMode != DesktopWindowMode.hidden) {
            return;
          }
        }
        _islandAnchor = null;
        _focused = false;
        await _nativeSetTaskbarProxy(keepTaskbar);
        await _nativeSetIslandMode(false, keepTaskbar: keepTaskbar);
        await windowManager.hide();
        _setMode(DesktopWindowMode.hidden);
      } finally {
        _transitioning = false;
      }
    }
  }

  Future<void> enterIslandMode({
    double width = kIslandWindowWidth,
    double height = kIslandWindowHeight,
  }) async {
    if (!isQingyaDesktop || !_ready) return;
    // 外部（如灵动岛形态同步）不得把已要求展示的主窗口重新拉回岛模式。
    if (_desiredMode == DesktopWindowMode.normal) return;
    await _enterIslandModeInternal(
      width: width,
      height: height,
      expectedShowSeq: _showSeq,
      keepTaskbar: _keepTaskbarInBackground,
    );
  }

  Future<void> _enterIslandModeInternal({
    double width = kIslandWindowWidth,
    double height = kIslandWindowHeight,
    required int expectedShowSeq,
    bool? keepTaskbar,
  }) async {
    if (!isQingyaDesktop || !_ready) return;
    var wait = 0;
    while (_transitioning && wait < 80) {
      if (_showSeq != expectedShowSeq ||
          _desiredMode == DesktopWindowMode.normal) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
      wait++;
    }
    if (_transitioning ||
        _showSeq != expectedShowSeq ||
        _desiredMode == DesktopWindowMode.normal) {
      return;
    }
    if (_mode == DesktopWindowMode.island) {
      await resizeIsland(width: width, height: height);
      return;
    }
    final previousMode = _mode;
    _transitioning = true;
    try {
      if (_showSeq != expectedShowSeq ||
          _desiredMode == DesktopWindowMode.normal) {
        return;
      }
      if (_mode == DesktopWindowMode.normal) {
        await _rememberMainBounds();
        if (_showSeq != expectedShowSeq ||
            _desiredMode == DesktopWindowMode.normal) {
          return;
        }
      }
      final w = width.roundToDouble().clamp(1.0, 10000.0);
      final h = height.roundToDouble().clamp(1.0, 10000.0);
      // 先挂好最小化任务栏代理（若本次是最小化进岛），再切原生 WS_POPUP + WS_EX_TOOLWINDOW 样式，
      // 彻底去掉 WS_CAPTION 导致的系统最小宽度钳制，同时保持任务栏图标不断档。
      final keep = keepTaskbar ?? _keepTaskbarInBackground;
      final nativeStyleOk = await _nativeSetIslandMode(
        true,
        keepTaskbar: keep,
      );
      if (!nativeStyleOk) {
        try {
          if (await _isWindowMaximized()) {
            await windowManager.unmaximize();
          }
          if (await _isWindowMinimized()) {
            await windowManager.restore();
          }
        } catch (_) {}
      }
      // 最小尺寸明显小于细条目标（同时原生 WM_GETMINMAXINFO 解除系统下限）。
      await windowManager.setMinimumSize(
        Size((w * 0.4).clamp(1.0, 40.0), (h * 0.4).clamp(1.0, 8.0)),
      );
      await windowManager.setMaximumSize(const Size(10000, 10000));
      await windowManager.setAsFrameless();
      await windowManager.setHasShadow(false);
      await windowManager.setBackgroundColor(const Color(0x00000000));
      await windowManager.setAlwaysOnTop(true);
      await windowManager.setResizable(false);
      // 先落到目标 HWND 并锁定当前显示器锚点，再切 island UI，避免视觉压缩。
      final usedNativeBounds = await _applyIslandBounds(
        width: w,
        height: h,
        lockMonitor: true,
        ensureVisible: true,
      );
      _focused = false;
      _setMode(DesktopWindowMode.island);
      if (!usedNativeBounds) {
        await windowManager.show();
      }
      // 放在落位/显示之后再隐藏任务栏按钮，避免 ShowWindow 重新把岛挂回任务栏。
      await windowManager.setSkipTaskbar(true);
      // 若进岛收尾期间用户已请求恢复主窗，跳过二次校准让 showMain 立刻接管。
      if (_showSeq == expectedShowSeq &&
          _desiredMode == DesktopWindowMode.island) {
        // Windows 偶发丢掉首帧尺寸，落位后用同一锁定锚点再校准一次（零漂移）。
        try {
          await _applyIslandBounds(
            width: w,
            height: h,
            lockMonitor: false,
            ensureVisible: false,
          );
        } catch (_) {}
      }
    } catch (e, st) {
      debugPrint('[QingyaWindow] enterIslandMode: $e\n$st');
      _islandAnchor = null;
      await _nativeSetTaskbarProxy(false);
      await _nativeSetIslandMode(false);
      // 进岛过程中任一步失败，都不能留下透明、置顶或不可调整大小的主窗。
      await _restoreNormalChromePropsBestEffort();
      try {
        await windowManager.hide();
        _setMode(DesktopWindowMode.hidden);
      } catch (_) {}
      if (_mode == DesktopWindowMode.island) {
        // 隐藏也失败时，保留实际可见性对应的模式，供下一次恢复调用。
        _setMode(previousMode);
      }
    } finally {
      _transitioning = false;
    }
  }

  Future<void> resizeIsland({
    required double width,
    required double height,
  }) async {
    if (!isQingyaDesktop || !_ready) return;
    if (_desiredMode != DesktopWindowMode.island) return;
    // 进岛过渡中稍等，避免播报 HWND 仍卡在细条高度被压扁
    var wait = 0;
    while (_transitioning && wait < 40) {
      if (_desiredMode != DesktopWindowMode.island) return;
      await Future<void>.delayed(const Duration(milliseconds: 25));
      wait++;
    }
    if (_mode != DesktopWindowMode.island ||
        _desiredMode != DesktopWindowMode.island) {
      return;
    }
    if (_transitioning) return;
    _transitioning = true;
    try {
      if (_mode != DesktopWindowMode.island ||
          _desiredMode != DesktopWindowMode.island) {
        return;
      }
      final w = width.roundToDouble().clamp(1.0, 10000.0);
      final h = height.roundToDouble().clamp(1.0, 10000.0);
      // 严格按锁定显示器的绝对锚点重算位置，绝不反读 getBounds() 避免累积右漂。
      await _applyIslandBounds(
        width: w,
        height: h,
        lockMonitor: false,
        ensureVisible: false,
      );
    } finally {
      _transitioning = false;
    }
  }

  /// 统一应用灵动岛几何位置：优先 Win32 原生按目标屏物理工作区 + 独立 DPI 一步落位，
  /// 失败时回退至固定绝对锚点纯 Dart 定位并钳制在工作区内。返回是否走原生路径。
  Future<bool> _applyIslandBounds({
    required double width,
    required double height,
    required bool lockMonitor,
    bool ensureVisible = false,
  }) async {
    final nativeOk = await _nativePositionIsland(
      width: width,
      height: height,
      lockMonitor: lockMonitor,
      ensureVisible: ensureVisible,
    );
    if (nativeOk) return true;

    final anchor = await _resolveIslandAnchor(lockMonitor: lockMonitor);
    final rect = computeIslandRect(
      anchor: anchor,
      width: width,
      height: height,
    );
    await windowManager.setBounds(rect, animate: false);
    return false;
  }

  Future<IslandAnchor> _resolveIslandAnchor({required bool lockMonitor}) async {
    final info = await _loadDisplays();
    final target = resolveTargetDisplay(
      displays: info.all,
      primary: info.primary,
      lockedDisplayId: lockMonitor ? null : _islandAnchor?.displayId,
      preferredBounds: lockMonitor ? _savedMainBounds() : null,
      cursorPoint: info.cursor,
    );
    final anchor = computeIslandAnchor(target);
    _islandAnchor = anchor;
    return anchor;
  }

  Future<void> hideCompletely() async {
    if (!isQingyaDesktop || !_ready) return;
    if (_desiredMode == DesktopWindowMode.normal) return;
    var wait = 0;
    while (_transitioning && wait < 40) {
      if (_desiredMode == DesktopWindowMode.normal) return;
      await Future<void>.delayed(const Duration(milliseconds: 25));
      wait++;
    }
    if (_transitioning ||
        _mode == DesktopWindowMode.normal ||
        _desiredMode == DesktopWindowMode.normal) {
      return;
    }
    _transitioning = true;
    try {
      if (_mode == DesktopWindowMode.normal ||
          _desiredMode == DesktopWindowMode.normal) {
        return;
      }
      _desiredMode = DesktopWindowMode.hidden;
      _islandAnchor = null;
      _focused = false;
      await _nativeSetTaskbarProxy(_keepTaskbarInBackground);
      await _nativeSetIslandMode(
        false,
        keepTaskbar: _keepTaskbarInBackground,
      );
      await windowManager.hide();
      _setMode(DesktopWindowMode.hidden);
    } finally {
      _transitioning = false;
    }
  }

  Future<void> quitApp() async {
    if (!isQingyaDesktop) return;
    _exitRequested = true;
    _keepTaskbarInBackground = false;
    _pendingKeepTaskbar = false;
    await _nativeSetTaskbarProxy(false);
    await _nativeSetIslandMode(false);
    try {
      await windowManager.setPreventClose(false);
      await windowManager.destroy();
    } catch (e) {
      debugPrint('[QingyaWindow] destroy: $e');
    }
  }

  /// 恢复边框/阴影/最小尺寸，用于从岛/背景返回主窗。
  Future<void> _restoreNormalChromeProps({bool restoreTaskbar = true}) async {
    await windowManager.setAlwaysOnTop(false);
    await windowManager.setResizable(true);
    await windowManager.setHasShadow(true);
    if (restoreTaskbar) {
      await windowManager.setSkipTaskbar(false);
    }
    await windowManager.setTitleBarStyle(
      TitleBarStyle.hidden,
      windowButtonVisibility: false,
    );
    await windowManager.setBackgroundColor(_windowBg);
    await windowManager.setMinimumSize(
      const Size(kDesktopMinWidth, kDesktopMinHeight),
    );
    await windowManager.setMaximumSize(const Size(10000, 10000));
  }

  /// 进岛失败时逐项恢复 chrome（窗口外观与行为属性），避免单个 API
  /// 失败导致后续属性完全没有机会回滚。
  Future<void> _restoreNormalChromePropsBestEffort() async {
    Object? firstError;

    Future<void> attempt(Future<void> Function() action) async {
      try {
        await action();
      } catch (e) {
        firstError ??= e;
      }
    }

    await attempt(() => windowManager.setAlwaysOnTop(false));
    await attempt(() => windowManager.setResizable(true));
    await attempt(() => windowManager.setHasShadow(true));
    await attempt(() => windowManager.setSkipTaskbar(false));
    await attempt(
      () => windowManager.setTitleBarStyle(
        TitleBarStyle.hidden,
        windowButtonVisibility: false,
      ),
    );
    await attempt(
      () => windowManager.setBackgroundColor(_windowBg),
    );
    await attempt(
      () => windowManager.setMinimumSize(
        const Size(kDesktopMinWidth, kDesktopMinHeight),
      ),
    );
    await attempt(
      () => windowManager.setMaximumSize(const Size(10000, 10000)),
    );

    if (firstError != null) {
      debugPrint('[QingyaWindow] chrome rollback partial failure: $firstError');
    }
  }

  Future<Rect> _targetMainRect() async {
    final info = await _loadDisplays();
    final size =
        _savedSize ?? const Size(kDesktopDefaultWidth, kDesktopDefaultHeight);
    final safeW =
        size.width < kDesktopMinWidth ? kDesktopDefaultWidth : size.width;
    final safeH =
        size.height < kDesktopMinHeight ? kDesktopDefaultHeight : size.height;
    final pos = _savedPosition;
    if (pos != null) {
      final raw = Rect.fromLTWH(
        pos.dx.roundToDouble(),
        pos.dy.roundToDouble(),
        safeW.roundToDouble(),
        safeH.roundToDouble(),
      );
      final targetDisplay = resolveTargetDisplay(
        displays: info.all,
        primary: info.primary,
        preferredBounds: raw,
        cursorPoint: info.cursor,
      );
      return clampRectToWorkArea(raw, targetDisplay.workArea);
    }
    // 没有历史位置时按当前光标所在显示器居中，避免固定坐标落到错误屏幕。
    final targetDisplay = resolveTargetDisplay(
      displays: info.all,
      primary: info.primary,
      cursorPoint: info.cursor,
    );
    final work = targetDisplay.workArea;
    final x = work.left + (work.width - safeW) / 2;
    final y = work.top + (work.height - safeH) / 2;
    return clampRectToWorkArea(
      Rect.fromLTWH(
        x.roundToDouble(),
        y.roundToDouble(),
        safeW.roundToDouble(),
        safeH.roundToDouble(),
      ),
      work,
    );
  }

  /// 主窗居中到光标所在显示器（找不到则主屏），避免跨双屏对半分。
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
      final info = await _loadDisplays();
      final display = resolveTargetDisplay(
        displays: info.all,
        primary: info.primary,
        cursorPoint: info.cursor,
      );
      final work = display.workArea;
      final x = (work.left + (work.width - width) / 2).roundToDouble();
      final y = (work.top + (work.height - height) / 2).roundToDouble();
      await windowManager.setPosition(Offset(x, y));
    } catch (e) {
      debugPrint('[QingyaWindow] center on display: $e');
      try {
        await windowManager.center();
      } catch (_) {}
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

  Future<
      ({
        DisplayGeometry primary,
        List<DisplayGeometry> all,
        Offset? cursor,
      })> _loadDisplays() async {
    final rawPrimary = await screenRetriever.getPrimaryDisplay();
    final primary = _toGeometry(rawPrimary);
    List<DisplayGeometry> all = <DisplayGeometry>[primary];
    Offset? cursor;
    try {
      final rawAll = await screenRetriever.getAllDisplays();
      if (rawAll.isNotEmpty) {
        all = rawAll.map(_toGeometry).toList(growable: false);
      }
      cursor = await screenRetriever.getCursorScreenPoint();
    } catch (_) {}
    return (primary: primary, all: all, cursor: cursor);
  }

  Rect? _savedMainBounds() {
    final position = _savedPosition;
    final size = _savedSize;
    if (position == null || size == null) return null;
    return Rect.fromLTWH(position.dx, position.dy, size.width, size.height);
  }

  void _setMode(DesktopWindowMode next) {
    if (_mode == next) return;
    _mode = next;
    if (next != DesktopWindowMode.normal) {
      _focused = false;
    }
    if (!_modeController.isClosed) {
      _modeController.add(next);
    }
  }

  @override
  void onWindowFocus() {
    if (_mode == DesktopWindowMode.normal) {
      _focused = true;
    }
  }

  @override
  void onWindowBlur() {
    _focused = false;
  }

  @override
  void onWindowClose() {
    if (_exitRequested) return;
    if (_mode != DesktopWindowMode.normal ||
        _desiredMode != DesktopWindowMode.normal) {
      return;
    }
    _pendingKeepTaskbar = false;
    if (!_closeRequested.isClosed) {
      _closeRequested.add(_showSeq);
    }
  }

  /// 系统/任务栏最小化：立刻还原并走关到托盘/岛同一路径。
  @override
  void onWindowMinimize() {
    if (_exitRequested || _transitioning || _redirectingMinimize) return;
    if (_mode != DesktopWindowMode.normal ||
        _desiredMode != DesktopWindowMode.normal) {
      return;
    }
    unawaited(_redirectMinimizeToBackground(_showSeq));
  }

  Future<void> _redirectMinimizeToBackground(int showSeq) async {
    if (_redirectingMinimize) return;
    _redirectingMinimize = true;
    try {
      // 确认窗口此刻确实处于系统最小化态，过滤 showMain 后延迟到达的过期事件。
      final minimized = await _isWindowMinimized();
      if (!minimized) return;
      if (_exitRequested ||
          _transitioning ||
          _showSeq != showSeq ||
          _mode != DesktopWindowMode.normal ||
          _desiredMode != DesktopWindowMode.normal) {
        return;
      }
      // 先同步退出系统最小化，再变成岛/托盘，避免卡在任务栏最小化态。
      final unminimized = await _nativeUnminimizeWindow();
      if (!unminimized) {
        await windowManager.restore();
      }
      if (_exitRequested ||
          _transitioning ||
          _showSeq != showSeq ||
          _mode != DesktopWindowMode.normal ||
          _desiredMode != DesktopWindowMode.normal) {
        return;
      }
      _pendingKeepTaskbar = true;
      if (!_closeRequested.isClosed) {
        _closeRequested.add(showSeq);
      }
    } catch (_) {
    } finally {
      _redirectingMinimize = false;
    }
  }

  /// 标题栏最小化按钮：收起为灵动岛/后台，默认保留任务栏图标便于点回主窗。
  void requestHideToBackground({bool keepTaskbar = true}) {
    if (_exitRequested) return;
    if (_mode != DesktopWindowMode.normal ||
        _desiredMode != DesktopWindowMode.normal) {
      return;
    }
    _pendingKeepTaskbar = keepTaskbar;
    if (!_closeRequested.isClosed) {
      _closeRequested.add(_showSeq);
    }
  }

  @override
  void onWindowMove() {
    if (_mode == DesktopWindowMode.normal && !_transitioning) {
      unawaited(_rememberMainBounds());
    }
  }

  @override
  void onWindowResize() {
    if (_mode == DesktopWindowMode.normal && !_transitioning) {
      unawaited(_rememberMainBounds());
    }
  }

  Future<void> dispose() async {
    if (_ready) {
      windowManager.removeListener(this);
    }
    if (_geometryHandlerBound) {
      _geometryChannel.setMethodCallHandler(null);
      _geometryHandlerBound = false;
    }
    await _nativeSetTaskbarProxy(false);
    await _nativeSetIslandMode(false);
    await _modeController.close();
    await _closeRequested.close();
  }
}
