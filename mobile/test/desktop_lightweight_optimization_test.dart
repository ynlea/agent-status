import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/app.dart';
import 'package:qingya/data/desktop/island_controller.dart';
import 'package:qingya/data/desktop/island_ipc_client.dart';
import 'package:qingya/data/desktop/island_ipc_models.dart';
import 'package:qingya/data/desktop/island_process_host_io.dart';
import 'package:qingya/data/desktop/tray_controller_io.dart';
import 'package:qingya/data/desktop/window_controller_io.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/status_repository.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_motion.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/desktop/desktop_host.dart';
import 'package:qingya/ui/desktop/island_process_app.dart';
import 'package:qingya/ui/pages/home_page.dart';
import 'package:qingya/ui/pages/mcp_gateway_page.dart';
import 'package:qingya/ui/pages/sessions_page.dart';
import 'package:qingya/ui/pages/skills_page.dart';
import 'package:qingya/ui/pages/usage_page.dart';
import 'package:qingya/ui/shell/responsive_layout.dart';
import 'package:qingya/ui/widgets/session_live_flow_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tray_manager/tray_manager.dart';

class _FakeStatusRepository extends StatusRepository {
  _FakeStatusRepository(super.ref, StatusSnapshot initial) {
    state = initial;
  }
}

class _FakeIslandWindowBridge implements IslandWindowBridge {
  int hideCount = 0;
  int exitCount = 0;

  @override
  Future<bool> positionIsland({
    required double width,
    required double height,
    String monitorDevice = '',
    bool lockMonitor = false,
    bool ensureVisible = false,
  }) async =>
      true;

  @override
  Future<void> hideIsland() async {
    hideCount++;
  }

  @override
  Future<void> exitIsland() async {
    exitCount++;
  }
}

class _FakeIpcClient extends IslandIpcClient {
  _FakeIpcClient() : super(port: 0, token: '');

  final _snapCtrl = StreamController<IslandRemoteSnapshot>.broadcast();
  final _resetCtrl = StreamController<void>.broadcast();
  final _shutdownCtrl = StreamController<void>.broadcast();
  final _disconnectCtrl = StreamController<void>.broadcast();
  final List<IslandRemoteEvent> sentEvents = [];

  @override
  Stream<IslandRemoteSnapshot> get snapshots => _snapCtrl.stream;

  @override
  Stream<void> get resetRequests => _resetCtrl.stream;

  @override
  Stream<void> get shutdownRequests => _shutdownCtrl.stream;

  @override
  Stream<void> get disconnected => _disconnectCtrl.stream;

  void pushSnapshot(IslandRemoteSnapshot snap) => _snapCtrl.add(snap);

  @override
  void sendReady() => sentEvents
      .add(const IslandRemoteEvent(type: IslandRemoteEventType.ready));

  @override
  void sendOpenMain() => sentEvents
      .add(const IslandRemoteEvent(type: IslandRemoteEventType.openMain));

  @override
  void sendCloseIsland() => sentEvents
      .add(const IslandRemoteEvent(type: IslandRemoteEventType.closeIsland));

  @override
  Future<void> dispose() async {
    await Future.wait<void>([
      _snapCtrl.close(),
      _resetCtrl.close(),
      _shutdownCtrl.close(),
      _disconnectCtrl.close(),
    ]);
  }
}

class _LoopHost extends StatefulWidget {
  const _LoopHost({
    required this.onCreateLoop,
    required this.onNotify,
  });

  final QingyaThrottledLoop Function(TickerProvider vsync) onCreateLoop;
  final VoidCallback onNotify;

  @override
  State<_LoopHost> createState() => _LoopHostState();
}

class _LoopHostState extends State<_LoopHost>
    with SingleTickerProviderStateMixin {
  late final QingyaThrottledLoop _loop;

  @override
  void initState() {
    super.initState();
    _loop = widget.onCreateLoop(this)
      ..addListener(widget.onNotify)
      ..start();
  }

  @override
  void dispose() {
    _loop
      ..removeListener(widget.onNotify)
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

Session _liveSession({String id = 's1', SessionState state = SessionState.working}) {
  return Session(
    machineId: 'm1',
    machineName: 'Workstation',
    agent: 'claude',
    sessionId: id,
    displayName: 'agent-status',
    state: state,
    message: '正在分析性能',
    realUsage: 18000,
    startedAt: DateTime.utc(2026, 12, 15, 9, 0),
    updatedAt: DateTime.utc(2026, 12, 15, 9, 10),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const geometryChannel = MethodChannel('qingya/window_geometry');
  const windowManagerChannel = MethodChannel('window_manager');
  const trayManagerChannel = MethodChannel('tray_manager');

  late List<MethodCall> geometryCalls;
  late List<IslandRemoteSnapshot> pushedSnapshots;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    geometryCalls = <MethodCall>[];
    pushedSnapshots = <IslandRemoteSnapshot>[];

    QingyaWindowController.instance.resetForTest(
      ready: true,
      mode: DesktopWindowMode.normal,
    );

    IslandProcessHost.instance.configureForTest(
      onSyncState: (snap) async {
        pushedSnapshots.add(snap);
      },
      onResetPresentation: () async {},
      onShutdown: () async {},
    );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(geometryChannel, (call) async {
      geometryCalls.add(call);
      if (call.method == 'getWindowState') {
        return <String, Object>{
          'minimized': false,
          'maximized': false,
          'visible': true,
          'focused': true,
        };
      }
      return true;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(windowManagerChannel, (call) async => true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(trayManagerChannel, (call) async => true);
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(geometryChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(windowManagerChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(trayManagerChannel, null);
    await IslandProcessHost.instance.resetForTest();
    QingyaWindowController.instance.resetForTest();
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('DesktopHost freezes TickerMode and triggers trimMemory in background',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      'island_enabled': true,
      'desktop_notify_channel': 'island',
    });
    final prefs = await SharedPreferences.getInstance();
    bool? observedTickerEnabled;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
        child: MaterialApp(
          theme: QingyaTheme.dark(),
          home: DesktopHost(
            onOpenSession: (_) {},
            child: Builder(
              builder: (context) {
                observedTickerEnabled = TickerMode.valuesOf(context).enabled;
                return const SizedBox.expand();
              },
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(observedTickerEnabled, isTrue);

    final wc = QingyaWindowController.instance;
    await wc.hideToBackground(preferIsland: true);
    await tester.pump();
    await tester.pump();
    expect(observedTickerEnabled, isFalse);
    expect(geometryCalls.any((c) => c.method == 'trimMemory'), isTrue);

    await wc.showMain();
    await tester.pump();
    await tester.pump();
    expect(observedTickerEnabled, isTrue);

    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('QingyaThrottledLoop caps callback cadence to configured FPS',
      (tester) async {
    var notifyCount = 0;
    late QingyaThrottledLoop loop;

    await tester.pumpWidget(
      MaterialApp(
        home: _LoopHost(
          onCreateLoop: (vsync) {
            loop = QingyaThrottledLoop(
              vsync: vsync,
              period: const Duration(milliseconds: 1000),
              minFrameInterval: const Duration(milliseconds: 50),
              reverse: true,
            );
            return loop;
          },
          onNotify: () => notifyCount++,
        ),
      ),
    );

    // 连续模拟 30 帧 16ms（总计 480ms），20 FPS 下应被稳定节流到 <= 10 次回调。
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(notifyCount, inInclusiveRange(6, 10));
    expect(loop.value, greaterThan(0.0));

    loop.stop(resetValue: 0.0);
    expect(loop.isAnimating, isFalse);
    expect(loop.value, 0.0);

    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets(
      'SessionLiveFlowPanel pauses cleanly in desktop background and stays safe across focus changes',
      (tester) async {
    final session = _liveSession();
    final vm = buildSessionFlowViewModel(
      sessions: [session],
      machines: const [
        Machine(
          machineId: 'm1',
          machineName: 'Workstation',
          platform: 'windows',
          online: true,
        ),
      ],
      childCountByParent: const {},
      historyItems: const [],
      targetMode: SessionFlowTargetMode.model,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: QingyaTheme.dark(),
        home: ShellBranchScope(
          visible: true,
          child: Scaffold(
            body: SizedBox(
              width: 1200,
              height: 680,
              child: SessionLiveFlowPanel(
                viewModel: vm,
                targetMode: SessionFlowTargetMode.model,
                onSelectSession: (_) {},
                sproutEnabled: true,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));

    final wc = QingyaWindowController.instance;
    wc.setFocusedForTest(false);
    await tester.pump(const Duration(milliseconds: 120));

    await wc.hideToBackground(preferIsland: false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    await wc.showMain();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    expect(tester.takeException(), isNull);

    debugDefaultTargetPlatformOverride = null;
  });

  test('IslandProcessHost stays single-process when invisible and tears down on disable',
      () async {
    await IslandProcessHost.instance.resetForTest();
    final host = IslandProcessHost.instance;
    host.idleTeardownDelay = const Duration(milliseconds: 20);

    // 1. 主窗前台（visible=false）不得拉起回环服务或子进程。
    await host.syncState(
      const IslandRemoteSnapshot(
        enabled: true,
        visible: false,
        connected: true,
      ),
    );
    expect(host.listenPort, isNull);
    expect(host.isConnected, isFalse);

    // 2. 启动回环服务后收到 enabled=false，必须立即关闭服务清理资源。
    final endpoint = await host.startServerForTest();
    expect(endpoint.port, greaterThan(0));
    expect(host.listenPort, endpoint.port);

    await host.syncState(
      const IslandRemoteSnapshot(
        enabled: false,
        visible: false,
        connected: true,
      ),
    );
    expect(host.listenPort, isNull);
  });

  testWidgets(
      'IslandProcessApp supports independent close from both hover capsule and command panel',
      (tester) async {
    final ipc = _FakeIpcClient();
    final bridge = _FakeIslandWindowBridge();
    addTearDown(ipc.dispose);

    await tester.pumpWidget(
      IslandProcessApp(
        ipcClient: ipc,
        windowBridge: bridge,
      ),
    );
    await tester.pump();

    final visibleSnap = IslandRemoteSnapshot(
      enabled: true,
      visible: true,
      reducedMotion: true,
      connected: true,
      onlineMachines: 2,
      workingSessions: 1,
      sessions: [_liveSession()],
    );

    // 1. 悬停胶囊上直接点击「关闭灵动岛」按钮。
    ipc.pushSnapshot(visibleSnap);
    await tester.pump();
    await tester.pump();

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(400, 300));
    addTearDown(mouse.removePointer);
    final stripCenter = tester.getCenter(find.byType(IslandProcessApp));
    await mouse.moveTo(Offset(stripCenter.dx, 8));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));

    final hoverClose = find.byKey(const Key('island-hover-close-button'));
    expect(hoverClose, findsOneWidget);
    await tester.tap(hoverClose);
    await tester.pump();
    expect(
      ipc.sentEvents.where((e) => e.type == IslandRemoteEventType.closeIsland),
      hasLength(1),
    );
    expect(bridge.hideCount, 1);

    // 2. 再次展示并展开卡片，点击卡片顶栏「关闭灵动岛」按钮。
    ipc.pushSnapshot(visibleSnap.copyWith(resetPresentation: true));
    await tester.pump();
    await tester.pump();
    await tester.tapAt(Offset(stripCenter.dx, 8));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));

    final cardClose = find.byKey(const Key('island-close-button'));
    expect(cardClose, findsOneWidget);
    await tester.tap(cardClose);
    await tester.pump();
    expect(
      ipc.sentEvents.where((e) => e.type == IslandRemoteEventType.closeIsland),
      hasLength(2),
    );
    expect(bridge.hideCount, 2);

    debugDefaultTargetPlatformOverride = null;
  });

  test('IslandController handles closeIsland event and tray toggle independently',
      () async {
    SharedPreferences.setMockInitialValues({
      'island_enabled': true,
      'desktop_notify_channel': 'island',
    });
    final prefs = await SharedPreferences.getInstance();

    final container = ProviderContainer(
      overrides: [
        sharedPrefsProvider.overrideWithValue(prefs),
        statusRepositoryProvider.overrideWith(
          (ref) => _FakeStatusRepository(
            ref,
            const StatusSnapshot(connected: true, sessions: []),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final ctrl = container.read(islandControllerProvider.notifier);
    final wc = QingyaWindowController.instance;
    await wc.hideToBackground(preferIsland: true);
    expect(wc.mode, DesktopWindowMode.island);

    // 1. 灵动岛发回 closeIsland -> 单独关闭灵动岛，主程序保留在隐藏托盘态（不退出）。
    pushedSnapshots.clear();
    IslandProcessHost.instance.emitEventForTest(
      const IslandRemoteEvent(type: IslandRemoteEventType.closeIsland),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(container.read(settingsProvider).islandEnabled, isFalse);
    expect(wc.mode, DesktopWindowMode.hidden);
    expect(pushedSnapshots.any((s) => !s.enabled && !s.visible), isTrue);

    // 2. 托盘菜单点击「开启灵动岛」-> 立即恢复并推送可见快照。
    var toggled = 0;
    TrayController.instance.setToggleIslandHandler(() {
      toggled++;
      unawaited(ctrl.setIslandEnabled(true));
    });
    addTearDown(() => TrayController.instance.setToggleIslandHandler(null));

    pushedSnapshots.clear();
    TrayController.instance.onTrayMenuItemClick(MenuItem(key: 'toggle_island'));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(toggled, 1);
    expect(container.read(settingsProvider).islandEnabled, isTrue);
    expect(wc.mode, DesktopWindowMode.island);
    expect(pushedSnapshots.any((s) => s.enabled && s.visible), isTrue);
  });

  testWidgets(
      'QingyaApp lazily mounts navigation branches and evicts inactive tabs in background',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    SharedPreferences.setMockInitialValues({
      'demo_mode': true,
      'island_enabled': false,
    });
    final prefs = await SharedPreferences.getInstance();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
        child: const QingyaApp(),
      ),
    );
    await tester.pumpAndSettle();

    // 首屏仅挂载当前首页，其余未访问的重页面（会话/用量/网关/技能）均不预挂载。
    expect(find.byType(HomePage, skipOffstage: false), findsOneWidget);
    expect(find.byType(SessionsPage, skipOffstage: false), findsNothing);
    expect(find.byType(UsagePage, skipOffstage: false), findsNothing);
    expect(find.byType(McpGatewayPage, skipOffstage: false), findsNothing);
    expect(find.byType(SkillsPage, skipOffstage: false), findsNothing);

    // 依次切换到「会话」「用量」后，当前与最近页保活在上限内。
    // 注：演示模式下会话页包含持续运行的实时流向动画，故使用定长 pump 完成转场，
    // 随后切到后台时再验证 pumpAndSettle 能立即静止（说明后台动画已彻底冻结）。
    await tester.tap(find.text('会话'));
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byType(SessionsPage, skipOffstage: false), findsOneWidget);

    await tester.tap(find.text('用量'));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(find.byType(UsagePage, skipOffstage: false), findsOneWidget);

    // 主窗收起到后台 -> 立即卸载非当前页（HomePage 与 SessionsPage 被回收释放内存）。
    await QingyaWindowController.instance.hideToBackground(preferIsland: false);
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.byType(UsagePage, skipOffstage: false), findsOneWidget);
    expect(find.byType(HomePage, skipOffstage: false), findsNothing);
    expect(find.byType(SessionsPage, skipOffstage: false), findsNothing);

    debugDefaultTargetPlatformOverride = null;
  });

  test('Win32 runner wires EcoQoS efficiency mode and debounced working-set trim',
      () {
    final header = File('windows/runner/flutter_window.h').readAsStringSync();
    final cpp = File('windows/runner/flutter_window.cpp').readAsStringSync();

    expect(header, contains('ScheduleBackgroundMemoryTrim'));
    expect(header, contains('CancelBackgroundMemoryTrim'));
    expect(cpp, contains('SetProcessEfficiencyMode'));
    expect(cpp, contains('TrimProcessMemory'));
    expect(cpp, contains('SetProcessWorkingSetSize'));
    expect(cpp, contains('kTrimMemoryTimerId'));
    expect(cpp, contains('if (method == "trimMemory")'));
    expect(cpp, contains('CancelBackgroundMemoryTrim();'));
  });
}
