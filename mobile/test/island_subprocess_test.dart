import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/desktop/desktop_platform.dart';
import 'package:qingya/data/desktop/island_ipc_client.dart';
import 'package:qingya/data/desktop/island_ipc_models.dart';
import 'package:qingya/data/desktop/island_models.dart';
import 'package:qingya/data/desktop/island_process_host_io.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/domain/sprout_growth.dart';
import 'package:qingya/ui/desktop/island_bar.dart';
import 'package:qingya/ui/desktop/island_process_app.dart';
import 'package:qingya/ui/widgets/common/agent_icon.dart';
import 'package:qingya/ui/widgets/common/qingya_sprout.dart';

class _RealHttpOverrides extends HttpOverrides {}

class _BrokenProxyHttpOverrides extends HttpOverrides {
  @override
  String findProxyFromEnvironment(Uri url, Map<String, String>? environment) {
    return 'PROXY 127.0.0.1:1';
  }
}

class _FakeIslandWindowBridge implements IslandWindowBridge {
  final List<
      ({
        double width,
        double height,
        String monitorDevice,
        bool lockMonitor,
        bool ensureVisible,
      })> positions = [];
  int hideCount = 0;
  int exitCount = 0;

  @override
  Future<bool> positionIsland({
    required double width,
    required double height,
    String monitorDevice = '',
    bool lockMonitor = false,
    bool ensureVisible = false,
  }) async {
    positions.add((
      width: width,
      height: height,
      monitorDevice: monitorDevice,
      lockMonitor: lockMonitor,
      ensureVisible: ensureVisible,
    ));
    return true;
  }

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
  bool _disposed = false;

  @override
  Stream<IslandRemoteSnapshot> get snapshots => _snapCtrl.stream;

  @override
  Stream<void> get resetRequests => _resetCtrl.stream;

  @override
  Stream<void> get shutdownRequests => _shutdownCtrl.stream;

  @override
  Stream<void> get disconnected => _disconnectCtrl.stream;

  void pushSnapshot(IslandRemoteSnapshot snap) => _snapCtrl.add(snap);
  void pushReset() => _resetCtrl.add(null);
  void pushShutdown() => _shutdownCtrl.add(null);

  @override
  void sendReady() {
    sentEvents.add(const IslandRemoteEvent(type: IslandRemoteEventType.ready));
  }

  @override
  void sendOpenMain() {
    sentEvents
        .add(const IslandRemoteEvent(type: IslandRemoteEventType.openMain));
  }

  @override
  void sendOpenSession({
    required String machineId,
    required String agent,
    required String sessionId,
  }) {
    sentEvents.add(
      IslandRemoteEvent(
        type: IslandRemoteEventType.openSession,
        machineId: machineId,
        agent: agent,
        sessionId: sessionId,
      ),
    );
  }

  @override
  void sendAnnouncementFinished({required bool dismissed}) {
    sentEvents.add(
      IslandRemoteEvent(
        type: IslandRemoteEventType.announcementFinished,
        dismissed: dismissed,
      ),
    );
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await Future.wait<void>([
      _snapCtrl.close(),
      _resetCtrl.close(),
      _shutdownCtrl.close(),
      _disconnectCtrl.close(),
    ]);
  }
}

Session _sampleSession({
  String id = 's1',
  String agent = 'claude',
  SessionState state = SessionState.confirm,
}) {
  return Session(
    machineId: 'm-win',
    machineName: 'ThinkPad-X1',
    agent: agent,
    sessionId: id,
    displayName: 'agent-status',
    state: state,
    message: '等待审批执行命令',
    startedAt: DateTime.utc(2026, 12, 10, 9, 30),
    realUsage: 120000,
    cwd: r'D:\work\agent-status',
  );
}

void main() {
  group('parseIslandLaunchArgs', () {
    test('returns null when --island is absent', () {
      expect(parseIslandLaunchArgs(const []), isNull);
      expect(parseIslandLaunchArgs(const ['--foo', 'bar']), isNull);
    });

    test('parses equals and space-separated arguments', () {
      final a = parseIslandLaunchArgs(const [
        '--island',
        '--island-port=54321',
        '--island-token=abc123',
      ]);
      expect(a, isNotNull);
      expect(a!.isValid, isTrue);
      expect(a.port, 54321);
      expect(a.token, 'abc123');

      final b = parseIslandLaunchArgs(const [
        '--island',
        '--island-port',
        '61234',
        '--island-token',
        'tok-xyz',
      ]);
      expect(b, isNotNull);
      expect(b!.isValid, isTrue);
      expect(b.port, 61234);
      expect(b.token, 'tok-xyz');
    });
  });

  group('IslandRemoteSnapshot serialization', () {
    test('round-trips sessions, announcement, sprout metadata, and monitor',
        () {
      final session = _sampleSession();
      final ann = IslandAnnouncement.fromSession(session);
      final original = IslandRemoteSnapshot(
        enabled: true,
        visible: true,
        reducedMotion: true,
        connected: true,
        monitorDevice: r'\\.\DISPLAY2',
        resetPresentation: true,
        onlineMachines: 3,
        workingSessions: 2,
        todayTokens: 9800000,
        todayCostUsd: 4.56,
        todayEvents: 42,
        sproutEnabled: true,
        sproutVariety: SproutVariety.aurora,
        sproutPot: SproutPot.mossStone,
        announcementId: 'ann-7',
        announcement: ann,
        sessions: [session],
      );

      final restored = IslandRemoteSnapshot.fromJson(original.toJson());
      expect(restored.enabled, isTrue);
      expect(restored.visible, isTrue);
      expect(restored.reducedMotion, isTrue);
      expect(restored.connected, isTrue);
      expect(restored.monitorDevice, r'\\.\DISPLAY2');
      expect(restored.resetPresentation, isTrue);
      expect(restored.onlineMachines, 3);
      expect(restored.workingSessions, 2);
      expect(restored.todayTokens, 9800000);
      expect(restored.todayCostUsd, 4.56);
      expect(restored.todayEvents, 42);
      expect(restored.sproutVariety, SproutVariety.aurora);
      expect(restored.sproutPot, SproutPot.mossStone);
      expect(restored.announcementId, 'ann-7');
      expect(restored.announcement?.sessionKey, ann.sessionKey);
      expect(restored.sessions, hasLength(1));
      expect(restored.sessions.single.sessionId, 's1');
      expect(restored.sessions.single.agent, 'claude');
      expect(restored.sessions.single.state, SessionState.confirm);
    });
  });

  group('Loopback IslandProcessHost <-> IslandIpcClient', () {
    tearDown(() async {
      await IslandProcessHost.instance.resetForTest();
    });

    test('rejects invalid token and delivers snapshots and events round-trip',
        () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final host = IslandProcessHost.instance;
        final endpoint = await host.startServerForTest();

        // 1. 错误令牌连接必须被拒绝。
        final badClient = HttpClient()..findProxy = (_) => 'DIRECT';
        addTearDown(() => badClient.close(force: true));
        final badReq = await badClient.getUrl(
          Uri.parse(
            'http://127.0.0.1:${endpoint.port}/island?token=wrong-token',
          ),
        );
        final badResp = await badReq.close();
        expect(badResp.statusCode, HttpStatus.forbidden);
        await badResp.drain<void>();

        // 2. 先写入最新快照再连接，验证冷启动连上后立即补发最新状态。
        await host.syncState(
          IslandRemoteSnapshot(
            enabled: true,
            visible: true,
            connected: true,
            monitorDevice: r'\\.\DISPLAY1',
            onlineMachines: 2,
            sessions: [_sampleSession()],
          ),
        );

        final client = IslandIpcClient(
          port: endpoint.port,
          token: endpoint.token,
        );
        addTearDown(client.dispose);

        final receivedSnaps = <IslandRemoteSnapshot>[];
        final snapCompleter = Completer<IslandRemoteSnapshot>();
        final snapSub = client.snapshots.listen((s) {
          receivedSnaps.add(s);
          if (!snapCompleter.isCompleted) snapCompleter.complete(s);
        });
        addTearDown(snapSub.cancel);

        final connected = await client.connect(maxAttempts: 5);
        expect(connected, isTrue);

        final firstSnap =
            await snapCompleter.future.timeout(const Duration(seconds: 2));
        expect(firstSnap.visible, isTrue);
        expect(firstSnap.monitorDevice, r'\\.\DISPLAY1');
        expect(firstSnap.sessions.single.sessionId, 's1');

        // 3. 子进程回传 openSession 与 openMain 事件。
        final hostEvents = <IslandRemoteEvent>[];
        final openSessionDone = Completer<IslandRemoteEvent>();
        final evSub = host.events.listen((ev) {
          hostEvents.add(ev);
          if (ev.type == IslandRemoteEventType.openSession &&
              !openSessionDone.isCompleted) {
            openSessionDone.complete(ev);
          }
        });
        addTearDown(evSub.cancel);

        client.sendOpenSession(
          machineId: 'm-win',
          agent: 'claude',
          sessionId: 's1',
        );
        final ev =
            await openSessionDone.future.timeout(const Duration(seconds: 2));
        expect(ev.machineId, 'm-win');
        expect(ev.agent, 'claude');
        expect(ev.sessionId, 's1');

        // 4. 主进程 shutdown 通知子进程优雅退出。
        final shutdownDone = Completer<void>();
        final shutSub = client.shutdownRequests.listen((_) {
          if (!shutdownDone.isCompleted) shutdownDone.complete();
        });
        addTearDown(shutSub.cancel);

        await host.shutdown();
        await shutdownDone.future.timeout(const Duration(seconds: 2));
        expect(receivedSnaps, isNotEmpty);
        expect(hostEvents, isNotEmpty);
      }, _RealHttpOverrides());
    });

    test('bypasses system HTTP proxy when connecting to loopback IPC',
        () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final host = IslandProcessHost.instance;
        final endpoint = await host.startServerForTest();

        await host.syncState(
          const IslandRemoteSnapshot(
            enabled: true,
            visible: true,
            connected: true,
            onlineMachines: 1,
          ),
        );

        final client = IslandIpcClient(
          port: endpoint.port,
          token: endpoint.token,
        );
        addTearDown(client.dispose);

        final snapCompleter = Completer<IslandRemoteSnapshot>();
        final snapSub = client.snapshots.listen((s) {
          if (!snapCompleter.isCompleted) snapCompleter.complete(s);
        });
        addTearDown(snapSub.cancel);

        final connected = await client.connect(maxAttempts: 3);
        expect(connected, isTrue);

        final snap =
            await snapCompleter.future.timeout(const Duration(seconds: 2));
        expect(snap.visible, isTrue);
        expect(snap.onlineMachines, 1);
      }, _BrokenProxyHttpOverrides());
    });
  });

  group('IslandProcessApp widget lifecycle', () {
    testWidgets(
        'renders Flutter IslandSurface with icons, morphs HWND, and dispatches actions',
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
      expect(find.byType(IslandSurface), findsNothing);
      expect(
        ipc.sentEvents.any((e) => e.type == IslandRemoteEventType.ready),
        isTrue,
      );

      final sessions = [
        _sampleSession(id: 's1', agent: 'claude', state: SessionState.confirm),
        _sampleSession(id: 's2', agent: 'codex', state: SessionState.working),
      ];

      // 1. 主窗退后台 -> 显示细条并锁定主窗所在显示器。
      ipc.pushSnapshot(
        IslandRemoteSnapshot(
          enabled: true,
          visible: true,
          reducedMotion: true,
          connected: true,
          monitorDevice: r'\\.\DISPLAY2',
          resetPresentation: true,
          onlineMachines: 2,
          workingSessions: 1,
          todayTokens: 8400000,
          todayCostUsd: 2.34,
          todayEvents: 28,
          sproutEnabled: true,
          sessions: sessions,
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byType(IslandSurface), findsOneWidget);
      expect(bridge.positions, hasLength(1));
      expect(bridge.positions.last.width, kIslandWindowStripWidth);
      expect(bridge.positions.last.height, kIslandWindowStripHeight);
      expect(bridge.positions.last.monitorDevice, r'\\.\DISPLAY2');
      expect(bridge.positions.last.lockMonitor, isTrue);
      expect(bridge.positions.last.ensureVisible, isTrue);

      // 2. 鼠标悬停到屏顶细条 -> 放大为悬停胶囊并渲染嫩芽徽章。
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(400, 300));
      addTearDown(mouse.removePointer);
      final stripHitPoint =
          tester.getRect(find.byType(IslandSurface)).topCenter +
              const Offset(0, 6);
      await mouse.moveTo(stripHitPoint);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(bridge.positions.last.width, kIslandWindowHoverWidth);
      expect(bridge.positions.last.height, kIslandWindowHoverHeight);
      expect(find.byType(QingyaSproutBadge), findsOneWidget);

      // 3. 点击胶囊 -> 展开卡片并复用真实 AgentIcon，点击「主窗口」回传 openMain 并隐藏。
      await tester.tapAt(stripHitPoint + const Offset(0, 12));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(bridge.positions.last.width, kIslandWindowCardWidth);
      expect(bridge.positions.last.height, kIslandWindowCardHeight);
      expect(find.byType(AgentIcon), findsNWidgets(2));

      await tester.tap(find.text('主窗口'));
      await tester.pump();
      expect(
        ipc.sentEvents.any((e) => e.type == IslandRemoteEventType.openMain),
        isTrue,
      );
      expect(bridge.hideCount, 1);

      // 4. 收到新播报快照 -> 自动放大为播报卡片；点击卡片关闭播报并上报 dismissed=true。
      ipc.pushSnapshot(
        IslandRemoteSnapshot(
          enabled: true,
          visible: true,
          reducedMotion: true,
          connected: true,
          monitorDevice: r'\\.\DISPLAY2',
          onlineMachines: 2,
          workingSessions: 1,
          announcementId: 'ann-1',
          announcement: IslandAnnouncement.fromSession(sessions.first),
          sessions: sessions,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(bridge.positions.last.width, kIslandWindowAnnounceWidth);
      expect(bridge.positions.last.height, kIslandWindowAnnounceHeight);

      await tester.tapAt(stripHitPoint + const Offset(0, 20));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(
        ipc.sentEvents.any(
          (e) =>
              e.type == IslandRemoteEventType.announcementFinished &&
              e.dismissed,
        ),
        isTrue,
      );

      // 5. 收到退出指令 -> 隐藏窗口并请求原生退出。
      ipc.pushShutdown();
      await tester.idle();
      await tester.pump();
      expect(bridge.hideCount, 2);
      expect(bridge.exitCount, 1);
    });
  });
}
