import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/desktop/island_controller.dart';
import 'package:qingya/data/desktop/window_controller_io.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/status_repository.dart';
import 'package:qingya/domain/models.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeStatusRepository extends StatusRepository {
  _FakeStatusRepository(super.ref, StatusSnapshot initial) {
    state = initial;
  }

  void push(StatusSnapshot next) {
    state = next;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const geometryChannel = MethodChannel('qingya/window_geometry');
  const windowManagerChannel = MethodChannel('window_manager');

  late List<MethodCall> geometryCalls;
  late List<MethodCall> wmCalls;
  late bool nativeMinimized;
  late bool nativeMaximized;
  late bool nativeSavedMaximized;
  late bool nativeVisible;
  Completer<void>? unminimizeGate;
  Completer<void>? captureBoundsGate;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    geometryCalls = <MethodCall>[];
    wmCalls = <MethodCall>[];
    nativeMinimized = false;
    nativeMaximized = false;
    nativeSavedMaximized = false;
    nativeVisible = true;
    unminimizeGate = null;
    captureBoundsGate = null;

    QingyaWindowController.instance.resetForTest(
      ready: true,
      mode: DesktopWindowMode.normal,
    );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(geometryChannel, (call) async {
      geometryCalls.add(call);
      switch (call.method) {
        case 'getWindowState':
          return <String, Object>{
            'minimized': nativeMinimized,
            'maximized': nativeMaximized,
            'visible': nativeVisible,
          };
        case 'unminimizeWindow':
          if (unminimizeGate != null) {
            await unminimizeGate!.future;
          }
          nativeMinimized = false;
          return true;
        case 'captureMainBounds':
          if (captureBoundsGate != null) {
            await captureBoundsGate!.future;
          }
          nativeSavedMaximized = nativeMaximized;
          return true;
        case 'setIslandMode':
          return true;
        case 'positionIsland':
          nativeMinimized = false;
          nativeMaximized = false;
          nativeVisible = true;
          return true;
        case 'restoreMainBounds':
          nativeMinimized = false;
          return <String, Object>{
            'restored': true,
            'maximized': nativeSavedMaximized,
          };
        case 'presentMainWindow':
          nativeMinimized = false;
          final args = call.arguments as Map<Object?, Object?>?;
          if (args?['preserveState'] != true) {
            nativeMaximized = args?['maximize'] == true;
          }
          nativeVisible = true;
          return true;
        case 'setMaximized':
          final args = call.arguments as Map<Object?, Object?>?;
          nativeMaximized = args?['maximized'] == true;
          return true;
        default:
          return true;
      }
    });

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(windowManagerChannel, (call) async {
      wmCalls.add(call);
      switch (call.method) {
        // 模拟 window_manager Windows 插件未初始化 WINDOWPLACEMENT 时返回脏值。
        case 'isMaximized':
        case 'isMinimized':
          return true;
        case 'getBounds':
          return <String, double>{
            'x': 120,
            'y': 80,
            'width': 1180,
            'height': 760,
          };
        default:
          return true;
      }
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(geometryChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(windowManagerChannel, null);
    QingyaWindowController.instance.resetForTest();
    debugDefaultTargetPlatformOverride = null;
  });

  test('island -> showMain uses native restore/present and ignores buggy wm queries',
      () async {
    final wc = QingyaWindowController.instance;
    nativeMaximized = true;

    await wc.hideToBackground(preferIsland: true);
    expect(wc.mode, DesktopWindowMode.island);
    expect(wc.isBackgroundDesired, isTrue);

    // 进岛走原生 SW_SHOWNOACTIVATE，不再调用抢焦点的 windowManager.show()。
    expect(wmCalls.where((c) => c.method == 'show'), isEmpty);
    final posIdx = geometryCalls.indexWhere((c) => c.method == 'positionIsland');
    expect(posIdx, greaterThanOrEqualTo(0));
    expect(
      (geometryCalls[posIdx].arguments as Map)['ensureVisible'],
      isTrue,
    );
    expect(
      wmCalls.any(
        (c) =>
            c.method == 'setSkipTaskbar' &&
            (c.arguments as Map)['isSkipTaskbar'] == true,
      ),
      isTrue,
    );

    geometryCalls.clear();
    wmCalls.clear();

    await wc.showMain();
    expect(wc.mode, DesktopWindowMode.normal);
    expect(wc.isBackgroundDesired, isFalse);

    // 恢复主窗必须依赖原生通道，不调用容易读到未初始化内存的 window_manager 状态查询与异步 restore。
    expect(
      geometryCalls.map((c) => c.method).toList(),
      containsAllInOrder([
        'setIslandMode',
        'restoreMainBounds',
        'presentMainWindow',
      ]),
    );
    final restoreCall =
        geometryCalls.firstWhere((c) => c.method == 'restoreMainBounds');
    expect((restoreCall.arguments as Map)['fromIsland'], isTrue);
    final presentCall =
        geometryCalls.firstWhere((c) => c.method == 'presentMainWindow');
    expect((presentCall.arguments as Map)['maximize'], isTrue);
    expect((presentCall.arguments as Map)['preserveState'], isFalse);
    expect(
      wmCalls.where(
        (c) =>
            c.method == 'isMaximized' ||
            c.method == 'isMinimized' ||
            c.method == 'restore' ||
            c.method == 'maximize' ||
            c.method == 'show' ||
            c.method == 'focus',
      ),
      isEmpty,
    );
  });

  test('showMain cancels in-flight hideToBackground and prevents auto-shrink',
      () async {
    final wc = QingyaWindowController.instance;
    captureBoundsGate = Completer<void>();

    final hideFuture = wc.hideToBackground(preferIsland: true);
    await Future<void>.delayed(const Duration(milliseconds: 10));

    // 在 hideToBackground 仍处于捕获边界阶段时用户请求打开主窗。
    final showFuture = wc.showMain();
    captureBoundsGate!.complete();

    await Future.wait([hideFuture, showFuture]);
    expect(wc.mode, DesktopWindowMode.normal);
    expect(wc.isBackgroundDesired, isFalse);
    expect(
      geometryCalls.where((c) => c.method == 'positionIsland'),
      isEmpty,
    );
  });

  test('stale or superseded onWindowMinimize never shrinks main window back',
      () async {
    final wc = QingyaWindowController.instance;
    final closeEvents = <int>[];
    final sub = wc.closeRequested.listen(closeEvents.add);
    addTearDown(sub.cancel);

    // 1. 过期事件：收到 onWindowMinimize 时窗口其实已非最小化态 -> 直接丢弃。
    nativeMinimized = false;
    wc.onWindowMinimize();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(closeEvents, isEmpty);

    // 2. 最小化重定向进行到一半时用户点击打开主窗 -> 立即作废，绝不补发关窗事件。
    nativeMinimized = true;
    unminimizeGate = Completer<void>();
    wc.onWindowMinimize();
    await Future<void>.delayed(const Duration(milliseconds: 10));

    await wc.showMain();
    unminimizeGate!.complete();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(closeEvents, isEmpty);
    expect(wc.mode, DesktopWindowMode.normal);
  });

  test('genuine system minimize unminimizes natively then emits close seq',
      () async {
    final wc = QingyaWindowController.instance;
    final closeEvents = <int>[];
    final sub = wc.closeRequested.listen(closeEvents.add);
    addTearDown(sub.cancel);

    nativeMinimized = true;
    wc.onWindowMinimize();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(
      geometryCalls.any((c) => c.method == 'unminimizeWindow'),
      isTrue,
    );
    expect(nativeMinimized, isFalse);
    expect(closeEvents, [wc.showIntentSeq]);
  });

  test(
      'coexistence mode (island + native notify): stale close seq cannot shrink main window after showMain',
      () async {
    SharedPreferences.setMockInitialValues({
      'island_enabled': true,
      'desktop_notify_channel': 'native',
    });
    final prefs = await SharedPreferences.getInstance();

    late _FakeStatusRepository fakeRepo;
    final container = ProviderContainer(
      overrides: [
        sharedPrefsProvider.overrideWithValue(prefs),
        statusRepositoryProvider.overrideWith((ref) {
          fakeRepo = _FakeStatusRepository(
            ref,
            const StatusSnapshot(connected: true, sessions: []),
          );
          return fakeRepo;
        }),
      ],
    );
    addTearDown(container.dispose);

    final islandCtrl = container.read(islandControllerProvider.notifier);
    final wc = QingyaWindowController.instance;

    // 1. 最小化主窗进入灵动岛。
    final firstSeq = wc.showIntentSeq;
    await islandCtrl.onMainCloseRequested(expectedShowSeq: firstSeq);
    expect(wc.mode, DesktopWindowMode.island);

    // 2. 点击原生通知/托盘/岛打开主窗。
    await wc.showMain();
    expect(wc.mode, DesktopWindowMode.normal);
    expect(wc.showIntentSeq, greaterThan(firstSeq));

    // 3. 过期的 close 请求晚到（携带旧 showSeq）以及新状态推送均不得把主窗缩回灵动岛。
    await islandCtrl.onMainCloseRequested(expectedShowSeq: firstSeq);
    fakeRepo.push(
      const StatusSnapshot(
        connected: true,
        sessions: [
          Session(
            machineId: 'm1',
            agent: 'claude',
            sessionId: 's1',
            displayName: 's1',
            state: SessionState.confirm,
            message: '等待确认',
          ),
        ],
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(wc.mode, DesktopWindowMode.normal);
    expect(wc.isBackgroundDesired, isFalse);
  });

  test('already-normal minimized window restores via native presentMainWindow(preserveState: true)',
      () async {
    final wc = QingyaWindowController.instance;
    nativeMinimized = true;

    await wc.showMain();

    expect(wc.mode, DesktopWindowMode.normal);
    expect(nativeMinimized, isFalse);
    final presentCall =
        geometryCalls.firstWhere((c) => c.method == 'presentMainWindow');
    expect((presentCall.arguments as Map)['preserveState'], isTrue);
    expect(
      wmCalls.where((c) => c.method == 'isMinimized' || c.method == 'restore'),
      isEmpty,
    );
  });

  test('minimize keeps taskbar proxy while close hides taskbar, and taskbar click restores main',
      () async {
    final wc = QingyaWindowController.instance;

    // 1. 标题栏最小化：保留任务栏代理，进岛时传递 keepTaskbar=true。
    wc.requestHideToBackground();
    final keepFromMinimize = wc.takePendingKeepTaskbar();
    expect(keepFromMinimize, isTrue);

    await wc.hideToBackground(
      preferIsland: true,
      keepTaskbar: keepFromMinimize,
    );
    expect(wc.mode, DesktopWindowMode.island);
    expect(wc.keepTaskbarInBackground, isTrue);
    final enterIslandCall = geometryCalls.lastWhere(
      (c) =>
          c.method == 'setIslandMode' &&
          (c.arguments as Map)['enabled'] == true,
    );
    expect((enterIslandCall.arguments as Map)['keepTaskbar'], isTrue);

    // 2. 点击任务栏代理图标触发原生回调 onTaskbarRestoreRequested -> 自动拉起主窗。
    geometryCalls.clear();
    await wc.handleGeometryCallbackForTest(
      const MethodCall('onTaskbarRestoreRequested'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(wc.mode, DesktopWindowMode.normal);
    expect(wc.keepTaskbarInBackground, isFalse);
    expect(
      geometryCalls.any((c) => c.method == 'presentMainWindow'),
      isTrue,
    );

    // 3. 系统/任务栏最小化同样保留任务栏图标。
    nativeMinimized = true;
    wc.onWindowMinimize();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(wc.takePendingKeepTaskbar(), isTrue);

    // 4. 点击关闭按钮（X）：不保留任务栏图标（走托盘/岛收起）。
    geometryCalls.clear();
    wc.onWindowClose();
    final keepFromClose = wc.takePendingKeepTaskbar();
    expect(keepFromClose, isFalse);

    await wc.hideToBackground(
      preferIsland: true,
      keepTaskbar: keepFromClose,
    );
    expect(wc.mode, DesktopWindowMode.island);
    expect(wc.keepTaskbarInBackground, isFalse);
    final closeIslandCall = geometryCalls.lastWhere(
      (c) =>
          c.method == 'setIslandMode' &&
          (c.arguments as Map)['enabled'] == true,
    );
    expect((closeIslandCall.arguments as Map)['keepTaskbar'], isFalse);

    // 5. 关闭灵动岛时最小化（preferIsland=false, keepTaskbar=true）：显式打开任务栏代理。
    await wc.showMain();
    geometryCalls.clear();
    await wc.hideToBackground(preferIsland: false, keepTaskbar: true);
    expect(wc.mode, DesktopWindowMode.hidden);
    expect(wc.keepTaskbarInBackground, isTrue);
    expect(
      geometryCalls.any(
        (c) =>
            c.method == 'setTaskbarProxy' &&
            (c.arguments as Map)['visible'] == true,
      ),
      isTrue,
    );

    // 6. 从任务栏右键关闭代理时仅取消任务栏保留，不破坏后台状态。
    await wc.handleGeometryCallbackForTest(
      const MethodCall('onTaskbarProxyClosed'),
    );
    expect(wc.keepTaskbarInBackground, isFalse);
  });
}
