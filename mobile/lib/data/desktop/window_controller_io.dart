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
  bool _ready = false;
  bool _focused = false;
  bool _exitRequested = false;
  bool _transitioning = false;
  final _modeController = StreamController<DesktopWindowMode>.broadcast();
  final _closeRequested = StreamController<void>.broadcast();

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
  Stream<void> get closeRequested => _closeRequested.stream;
  bool get isReady => _ready;
  bool get isBackground =>
      _mode == DesktopWindowMode.hidden || _mode == DesktopWindowMode.island;

  /// 主窗口是否正处于可见且获得焦点的前台状态（用于原生通知前台免打扰）。
  bool get isMainWindowForeground => _mode == DesktopWindowMode.normal && _focused;

  // ---------------------------------------------------------------------------
  // Win32 原生几何通道封装（缺失或调用失败时返回 null/false，自动无缝降级）
  // ---------------------------------------------------------------------------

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
  }) async {
    try {
      final res = await _geometryChannel.invokeMethod<bool>(
        'positionIsland',
        <String, Object>{
          'width': width,
          'height': height,
          'lockMonitor': lockMonitor,
        },
      );
      return res == true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _nativeSetIslandMode(bool enabled) async {
    try {
      await _geometryChannel.invokeMethod<bool>(
        'setIslandMode',
        <String, Object>{'enabled': enabled},
      );
    } catch (_) {}
  }

  Future<({bool restored, bool maximized})?> _nativeRestoreMainBounds() async {
    try {
      final raw = await _geometryChannel.invokeMapMethod<String, dynamic>(
        'restoreMainBounds',
        <String, Object>{
          'defaultWidth': kDesktopDefaultWidth,
          'defaultHeight': kDesktopDefaultHeight,
          'minWidth': kDesktopMinWidth,
          'minHeight': kDesktopMinHeight,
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
      final maximized = await windowManager.isMaximized();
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
    var wait = 0;
    while (_transitioning && wait < 40) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      wait++;
    }
    if (_transitioning) return;
    _transitioning = true;
    try {
      final wasMinimized = await windowManager.isMinimized();

      // 已处于主窗模式（例如最小化到任务栏或被其他窗口遮挡）：避免重设边界触发最大化闪烁。
      if (_mode == DesktopWindowMode.normal) {
        if (wasMinimized) {
          await windowManager.restore();
        }
        await windowManager.setSkipTaskbar(false);
        await windowManager.show();
        await windowManager.focus();
        _focused = true;
        return;
      }

      _islandAnchor = null;
      await _nativeSetIslandMode(false);
      if (wasMinimized) {
        await windowManager.restore();
      }
      await windowManager.setBackgroundColor(_windowBg);
      await _restoreNormalChromeProps();

      // 托盘隐藏期间若窗口原本仍保持最大化，直接展示聚焦，避免先还原再最大化的抖动。
      final alreadyMaximized = await windowManager.isMaximized();
      if (!alreadyMaximized) {
        final nativeResult = await _nativeRestoreMainBounds();
        final shouldMaximize =
            nativeResult != null ? nativeResult.maximized : _savedMaximized;
        if (nativeResult == null || !nativeResult.restored) {
          final target = await _targetMainRect();
          try {
            await windowManager.setBounds(target);
          } catch (_) {}
        }

        if (shouldMaximize && !(await windowManager.isMaximized())) {
          try {
            await windowManager.maximize();
          } catch (_) {}
        }
      }
      _setMode(DesktopWindowMode.normal);
      await windowManager.setSkipTaskbar(false);
      await windowManager.setBackgroundColor(_windowBg);
      if (await windowManager.isMinimized()) {
        await windowManager.restore();
      }
      await windowManager.show();
      await windowManager.focus();
      _focused = true;
    } catch (e, st) {
      debugPrint('[QingyaWindow] showMain failed: $e\n$st');
      _setMode(DesktopWindowMode.normal);
      await _nativeSetIslandMode(false);
      try {
        if (await windowManager.isMinimized()) {
          await windowManager.restore();
        }
        await _restoreNormalChromeProps();
        await windowManager.setBackgroundColor(_windowBg);
        await windowManager.setMinimumSize(
          const Size(kDesktopMinWidth, kDesktopMinHeight),
        );
        await _setSnappedSize(kDesktopDefaultWidth, kDesktopDefaultHeight);
        await _centerOnActiveDisplay(
          width: kDesktopDefaultWidth,
          height: kDesktopDefaultHeight,
        );
        await windowManager.show();
        await windowManager.focus();
      } catch (e2) {
        debugPrint('[QingyaWindow] showMain fallback: $e2');
      }
    } finally {
      _transitioning = false;
    }
  }

  Future<void> hideToBackground({required bool preferIsland}) async {
    if (!isQingyaDesktop || !_ready) return;
    var wait = 0;
    while (_transitioning && wait < 40) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      wait++;
    }
    if (_transitioning) return;
    // 已在岛模式：仍要落到目标尺寸，避免细条停留在错误 HWND 上被压扁。
    if (_mode == DesktopWindowMode.island) {
      if (preferIsland) {
        await enterIslandMode();
      }
      return;
    }
    if (_mode == DesktopWindowMode.normal) {
      await _rememberMainBounds();
    }
    if (preferIsland) {
      await enterIslandMode();
    } else {
      _islandAnchor = null;
      _focused = false;
      await _nativeSetIslandMode(false);
      await windowManager.hide();
      _setMode(DesktopWindowMode.hidden);
    }
  }

  Future<void> enterIslandMode({
    double width = kIslandWindowWidth,
    double height = kIslandWindowHeight,
  }) async {
    if (!isQingyaDesktop || !_ready) return;
    var wait = 0;
    while (_transitioning && wait < 40) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      wait++;
    }
    if (_transitioning) return;
    if (_mode == DesktopWindowMode.island) {
      await resizeIsland(width: width, height: height);
      return;
    }
    final previousMode = _mode;
    _transitioning = true;
    try {
      if (_mode == DesktopWindowMode.normal) {
        await _rememberMainBounds();
      }
      final w = width.roundToDouble().clamp(1.0, 10000.0);
      final h = height.roundToDouble().clamp(1.0, 10000.0);
      try {
        if (await windowManager.isMaximized()) {
          await windowManager.unmaximize();
        }
      } catch (_) {}
      // 先切原生 WS_POPUP 样式，彻底去掉 WS_CAPTION 导致的系统最小宽度钳制。
      await _nativeSetIslandMode(true);
      // 最小尺寸明显小于细条目标（同时原生 WM_GETMINMAXINFO 解除系统下限）。
      await windowManager.setMinimumSize(
        Size((w * 0.4).clamp(1.0, 40.0), (h * 0.4).clamp(1.0, 8.0)),
      );
      await windowManager.setMaximumSize(const Size(10000, 10000));
      await windowManager.setAsFrameless();
      await windowManager.setHasShadow(false);
      await windowManager.setBackgroundColor(const Color(0x00000000));
      await windowManager.setAlwaysOnTop(true);
      await windowManager.setSkipTaskbar(true);
      await windowManager.setResizable(false);
      // 先落到目标 HWND 并锁定当前显示器锚点，再切 island UI，避免视觉压缩。
      await _applyIslandBounds(width: w, height: h, lockMonitor: true);
      _focused = false;
      _setMode(DesktopWindowMode.island);
      await windowManager.show();
      // Windows 偶发丢掉首帧尺寸，show 后用同一锁定锚点再校准一次（零漂移）。
      try {
        await _applyIslandBounds(width: w, height: h, lockMonitor: false);
      } catch (_) {}
    } catch (e, st) {
      debugPrint('[QingyaWindow] enterIslandMode: $e\n$st');
      _islandAnchor = null;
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
    // 进岛过渡中稍等，避免播报 HWND 仍卡在细条高度被压扁
    var wait = 0;
    while (_transitioning && wait < 40) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      wait++;
    }
    if (_mode != DesktopWindowMode.island) return;
    if (_transitioning) return;
    _transitioning = true;
    try {
      if (_mode != DesktopWindowMode.island) return;
      final w = width.roundToDouble().clamp(1.0, 10000.0);
      final h = height.roundToDouble().clamp(1.0, 10000.0);
      // 严格按锁定显示器的绝对锚点重算位置，绝不反读 getBounds() 避免累积右漂。
      await _applyIslandBounds(width: w, height: h, lockMonitor: false);
    } finally {
      _transitioning = false;
    }
  }

  /// 统一应用灵动岛几何位置：优先 Win32 原生按目标屏物理工作区 + 独立 DPI 一步落位，
  /// 失败时回退至固定绝对锚点纯 Dart 定位并钳制在工作区内。
  Future<void> _applyIslandBounds({
    required double width,
    required double height,
    required bool lockMonitor,
  }) async {
    final nativeOk = await _nativePositionIsland(
      width: width,
      height: height,
      lockMonitor: lockMonitor,
    );
    if (nativeOk) return;

    final anchor = await _resolveIslandAnchor(lockMonitor: lockMonitor);
    final rect = computeIslandRect(
      anchor: anchor,
      width: width,
      height: height,
    );
    await windowManager.setBounds(rect, animate: false);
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
    var wait = 0;
    while (_transitioning && wait < 40) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      wait++;
    }
    if (_transitioning || _mode == DesktopWindowMode.normal) return;
    _transitioning = true;
    try {
      if (_mode == DesktopWindowMode.normal) return;
      _islandAnchor = null;
      _focused = false;
      await _nativeSetIslandMode(false);
      await windowManager.hide();
      _setMode(DesktopWindowMode.hidden);
    } finally {
      _transitioning = false;
    }
  }

  Future<void> quitApp() async {
    if (!isQingyaDesktop) return;
    _exitRequested = true;
    await _nativeSetIslandMode(false);
    try {
      await windowManager.setPreventClose(false);
      await windowManager.destroy();
    } catch (e) {
      debugPrint('[QingyaWindow] destroy: $e');
    }
  }

  /// 恢复边框/阴影/最小尺寸，用于从岛/背景返回主窗。
  Future<void> _restoreNormalChromeProps() async {
    await windowManager.setAlwaysOnTop(false);
    await windowManager.setResizable(true);
    await windowManager.setHasShadow(true);
    await windowManager.setSkipTaskbar(false);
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
    if (!_closeRequested.isClosed) {
      _closeRequested.add(null);
    }
  }

  /// 系统/任务栏最小化：立刻还原并走关到托盘/岛同一路径。
  @override
  void onWindowMinimize() {
    if (_exitRequested) return;
    if (_mode != DesktopWindowMode.normal) return;
    unawaited(_redirectMinimizeToBackground());
  }

  Future<void> _redirectMinimizeToBackground() async {
    try {
      // 先退出系统最小化，再变成岛/托盘，避免卡在任务栏最小化态
      if (await windowManager.isMinimized()) {
        await windowManager.restore();
      }
    } catch (_) {}
    if (_exitRequested || _mode != DesktopWindowMode.normal) return;
    if (!_closeRequested.isClosed) {
      _closeRequested.add(null);
    }
  }

  /// 标题栏最小化按钮：与关闭一样收进背景（岛/托盘）。
  void requestHideToBackground() {
    if (_exitRequested) return;
    if (!_closeRequested.isClosed) {
      _closeRequested.add(null);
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
    await _nativeSetIslandMode(false);
    await _modeController.close();
    await _closeRequested.close();
  }
}
