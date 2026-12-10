import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/desktop/island_controller.dart';
import 'package:qingya/data/desktop/island_ipc_models.dart';
import 'package:qingya/data/desktop/island_process_host_io.dart';
import 'package:qingya/data/desktop/window_controller_io.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/status_repository.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/desktop/desktop_host.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeStatusRepository extends StatusRepository {
  _FakeStatusRepository(super.ref, StatusSnapshot initial) {
    state = initial;
  }

  void push(StatusSnapshot next) {
    state = next;
  }
}

class _MountCountingChild extends StatefulWidget {
  const _MountCountingChild({required this.onInit});

  final VoidCallback onInit;

  @override
  State<_MountCountingChild> createState() => _MountCountingChildState();
}

class _MountCountingChildState extends State<_MountCountingChild> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) => const Text('main-content-mounted');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const geometryChannel = MethodChannel('qingya/window_geometry');
  const windowManagerChannel = MethodChannel('window_manager');

  late List<MethodCall> geometryCalls;
  late List<IslandRemoteSnapshot> pushedSnapshots;
  late int resetCount;
  late List<MethodCall> wmCalls;
  late bool nativeMinimized;
  late bool nativeMaximized;
  late bool nativeVisible;
  Completer<void>? hideGate;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    geometryCalls = <MethodCall>[];
    pushedSnapshots = <IslandRemoteSnapshot>[];
    resetCount = 0;
    wmCalls = <MethodCall>[];
    nativeMinimized = false;
    nativeMaximized = false;
    nativeVisible = true;
    hideGate = null;

    QingyaWindowController.instance.resetForTest(
      ready: true,
      mode: DesktopWindowMode.normal,
    );

    IslandProcessHost.instance.configureForTest(
      onSyncState: (snap) async {
        pushedSnapshots.add(snap);
      },
      onResetPresentation: () async {
        resetCount++;
      },
      onShutdown: () async {},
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
            'focused': nativeVisible && !nativeMinimized,
          };
        case 'minimizeWindow':
          nativeMinimized = true;
          return true;
        case 'hideWindow':
          if (hideGate != null) {
            await hideGate!.future;
          }
          nativeVisible = false;
          return true;
        case 'presentMainWindow':
          nativeMinimized = false;
          nativeVisible = true;
          return true;
        case 'setMaximized':
          final args = call.arguments as Map<Object?, Object?>?;
          nativeMaximized = args?['maximized'] == true;
          return true;
        case 'setThemeBackground':
          return true;
        default:
          return true;
      }
    });

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(windowManagerChannel, (call) async {
      wmCalls.add(call);
      switch (call.method) {
        // 模拟 window_manager 未初始化 WINDOWPLACEMENT 返回脏值。
        case 'isMaximized':
        case 'isMinimized':
          return true;
        default:
          return true;
      }
    });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(geometryChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(windowManagerChannel, null);
    await IslandProcessHost.instance.resetForTest();
    QingyaWindowController.instance.resetForTest();
    debugDefaultTargetPlatformOverride = null;
  });

  test('minimizeMain uses native SC_MINIMIZE and records monitor device',
      () async {
    final wc = QingyaWindowController.instance;
    wc.setIslandPreferred(true);

    await wc.minimizeMain();
    expect(
      geometryCalls.map((c) => c.method),
      contains('minimizeWindow'),
    );
    expect(nativeMinimized, isTrue);

    // 原生层发出最小化可见性事件 -> 自动进入独立灵动岛后台态并携带主窗所在显示器设备名。
    await wc.handleGeometryCallbackForTest(
      const MethodCall('onMainVisibilityChanged', {
        'visible': false,
        'minimized': true,
        'maximized': false,
        'monitorDevice': r'\\.\DISPLAY2',
      }),
    );
    expect(wc.mode, DesktopWindowMode.island);
    expect(wc.isBackground, isTrue);
    expect(wc.lastMonitorDevice, r'\\.\DISPLAY2');
    expect(
      wmCalls.where(
        (c) =>
            c.method == 'setAsFrameless' ||
            c.method == 'setSkipTaskbar' ||
            c.method == 'restore' ||
            c.method == 'setBounds',
      ),
      isEmpty,
    );

    // 任务栏再次点击恢复 -> 原生直接发回 visible=true，无需假替身窗口或样式重拼。
    await wc.handleGeometryCallbackForTest(
      const MethodCall('onMainVisibilityChanged', {
        'visible': true,
        'minimized': false,
        'maximized': true,
      }),
    );
    expect(wc.mode, DesktopWindowMode.normal);
    expect(wc.isBackground, isFalse);
  });

  test('showMain presents main window atomically without buggy wm queries',
      () async {
    final wc = QingyaWindowController.instance;
    await wc.hideToBackground(preferIsland: true, keepTaskbar: false);
    expect(wc.mode, DesktopWindowMode.island);
    expect(nativeVisible, isFalse);

    geometryCalls.clear();
    wmCalls.clear();

    await wc.showMain();
    expect(wc.mode, DesktopWindowMode.normal);
    expect(nativeVisible, isTrue);
    expect(
      geometryCalls.map((c) => c.method).toList(),
      ['presentMainWindow'],
    );
    expect(
      (geometryCalls.single.arguments as Map)['preserveState'],
      isTrue,
    );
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

  test('showMain cancels in-flight hideToBackground cleanly', () async {
    final wc = QingyaWindowController.instance;
    hideGate = Completer<void>();

    final hideFuture = wc.hideToBackground(preferIsland: true);
    await Future<void>.delayed(const Duration(milliseconds: 10));

    final showFuture = wc.showMain();
    hideGate!.complete();

    await Future.wait([hideFuture, showFuture]);
    expect(wc.mode, DesktopWindowMode.normal);
    expect(wc.isBackgroundDesired, isFalse);
    expect(nativeVisible, isTrue);
  });

  test('toggleMaximize and native maximized events stay synchronized',
      () async {
    final wc = QingyaWindowController.instance;
    final states = <bool>[];
    final sub = wc.maximizedStream.listen(states.add);
    addTearDown(sub.cancel);

    await wc.toggleMaximize();
    expect(nativeMaximized, isTrue);
    expect(
      geometryCalls.any(
        (c) =>
            c.method == 'setMaximized' &&
            (c.arguments as Map)['maximized'] == true,
      ),
      isTrue,
    );

    await wc.handleGeometryCallbackForTest(
      const MethodCall('onMainMaximizedChanged', {'maximized': true}),
    );
    await wc.handleGeometryCallbackForTest(
      const MethodCall('onMainMaximizedChanged', {'maximized': false}),
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(states, [true, false]);
  });

  test(
      'IslandController syncs snapshots to child process host and handles remote events',
      () async {
    SharedPreferences.setMockInitialValues({
      'island_enabled': true,
      'desktop_notify_channel': 'island',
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

    final openedSessions = <IslandOpenSessionRequest>[];
    final sub = islandCtrl.openSessionRequests.listen(openedSessions.add);
    addTearDown(sub.cancel);

    // 1. 关主窗退后台 -> 重置岛形态、隐藏主窗，并将 visible=true 推给独立子进程宿主。
    final firstSeq = wc.showIntentSeq;
    pushedSnapshots.clear();
    resetCount = 0;
    await islandCtrl.onMainCloseRequested(expectedShowSeq: firstSeq);
    expect(wc.mode, DesktopWindowMode.island);
    expect(resetCount, greaterThanOrEqualTo(1));
    expect(pushedSnapshots.any((s) => s.visible && s.enabled), isTrue);

    // 2. 后台收到新待确认会话 -> 推送带 announcement 的远端快照。
    pushedSnapshots.clear();
    fakeRepo.push(
      const StatusSnapshot(
        connected: true,
        sessions: [
          Session(
            machineId: 'm1',
            machineName: 'Workstation',
            agent: 'claude',
            sessionId: 's1',
            displayName: 'agent-status',
            state: SessionState.confirm,
            message: '等待确认',
          ),
        ],
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(
      pushedSnapshots.any((s) => s.announcement != null && s.visible),
      isTrue,
    );

    // 3. 灵动岛子进程点击某条会话 -> 向上层抛出定位请求。
    IslandProcessHost.instance.emitEventForTest(
      const IslandRemoteEvent(
        type: IslandRemoteEventType.openSession,
        machineId: 'm1',
        agent: 'claude',
        sessionId: 's1',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(openedSessions, hasLength(1));
    expect(openedSessions.single.sessionId, 's1');

    // 4. 灵动岛子进程点击「主窗口」-> 恢复主窗并同步 visible=false。
    IslandProcessHost.instance.emitEventForTest(
      const IslandRemoteEvent(type: IslandRemoteEventType.openMain),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(wc.mode, DesktopWindowMode.normal);

    // 5. 过期关窗请求不得再把主窗拉回后台。
    await islandCtrl.onMainCloseRequested(expectedShowSeq: firstSeq);
    expect(wc.mode, DesktopWindowMode.normal);
  });

  testWidgets(
      'DesktopHost keeps main UI child mounted across normal <-> island transitions (zero rebuild hitch)',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      'island_enabled': true,
      'desktop_notify_channel': 'island',
    });
    final prefs = await SharedPreferences.getInstance();
    var initCount = 0;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
        ],
        child: MaterialApp(
          theme: QingyaTheme.dark(),
          home: DesktopHost(
            onOpenSession: (_) {},
            child: _MountCountingChild(onInit: () => initCount++),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(initCount, 1);
    expect(find.text('main-content-mounted'), findsOneWidget);

    final wc = QingyaWindowController.instance;
    await wc.hideToBackground(preferIsland: true);
    await tester.pump();
    expect(wc.mode, DesktopWindowMode.island);
    // 主窗组件树必须保持挂载，不得因切岛而被卸载重建。
    expect(initCount, 1);
    expect(find.text('main-content-mounted'), findsOneWidget);

    await wc.showMain();
    await tester.pump();
    expect(wc.mode, DesktopWindowMode.normal);
    expect(initCount, 1);
    expect(find.text('main-content-mounted'), findsOneWidget);

    // testWidgets 在 tearDown 之前就会校验调试平台覆写是否已复位。
    debugDefaultTargetPlatformOverride = null;
  });

  test('Win32 FlutterWindow resets destroying_ in OnCreate after pre-create Destroy',
      () {
    final cpp = File('windows/runner/flutter_window.cpp').readAsStringSync();
    final onCreateIdx = cpp.indexOf('bool FlutterWindow::OnCreate()');
    final onDestroyIdx = cpp.indexOf('void FlutterWindow::OnDestroy()');
    expect(onCreateIdx, greaterThanOrEqualTo(0));
    expect(onDestroyIdx, greaterThan(onCreateIdx));
    final onCreateBody = cpp.substring(onCreateIdx, onDestroyIdx);
    expect(onCreateBody, contains('destroying_ = false;'));
  });
}
