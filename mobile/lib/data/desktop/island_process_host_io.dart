import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'desktop_platform.dart';
import 'island_ipc_models.dart';

/// 主进程侧的独立灵动岛子进程托管器与本机回环 WebSocket 桥接。
///
/// 职责：
/// 1. 监听本机回环随机端口（127.0.0.1:0）并校验一次性随机令牌；
/// 2. 通过 Win32 原生通道（`qingya/island_process`）拉起/回收绑定 Job Object 的
///    `qingya.exe --island` 独立进程，确保主进程退出或异常崩溃时子进程零残留；
/// 3. 将最新状态快照实时推送给灵动岛进程，并在子进程冷启动连上后自动补发最新快照；
/// 4. 转发子进程上报的点击主窗、跳转会话与播报结束事件。
class IslandProcessHost {
  IslandProcessHost._();

  static final IslandProcessHost instance = IslandProcessHost._();

  static const MethodChannel _processChannel =
      MethodChannel('qingya/island_process');

  final StreamController<IslandRemoteEvent> _eventsController =
      StreamController<IslandRemoteEvent>.broadcast();

  static const Duration defaultIdleTeardownDelay = Duration(seconds: 3);

  HttpServer? _server;
  WebSocket? _client;
  StreamSubscription<dynamic>? _clientSub;
  String _token = '';
  bool _startingServer = false;
  bool _spawningChild = false;
  bool _shuttingDown = false;
  int _spawnGen = 0;
  DateTime? _lastSpawnAttempt;
  Timer? _respawnTimer;
  Timer? _idleTeardownTimer;
  IslandRemoteSnapshot? _latestSnapshot;
  bool _pendingResetPresentation = false;

  @visibleForTesting
  Duration idleTeardownDelay = defaultIdleTeardownDelay;

  // 测试注入桩（单测无需起真实子进程或原生通道）。
  Future<void> Function(IslandRemoteSnapshot snapshot)? _testSyncHook;
  Future<void> Function()? _testResetHook;
  Future<void> Function()? _testShutdownHook;

  Stream<IslandRemoteEvent> get events => _eventsController.stream;
  bool get isConnected => _client != null;
  int? get listenPort => _server?.port;
  String get token => _token;

  @visibleForTesting
  void configureForTest({
    Future<void> Function(IslandRemoteSnapshot snapshot)? onSyncState,
    Future<void> Function()? onResetPresentation,
    Future<void> Function()? onShutdown,
  }) {
    _testSyncHook = onSyncState;
    _testResetHook = onResetPresentation;
    _testShutdownHook = onShutdown;
    _shuttingDown = false;
  }

  @visibleForTesting
  void emitEventForTest(IslandRemoteEvent event) {
    if (!_eventsController.isClosed) {
      _eventsController.add(event);
    }
  }

  @visibleForTesting
  Future<void> resetForTest() async {
    _testSyncHook = null;
    _testResetHook = null;
    _testShutdownHook = null;
    _latestSnapshot = null;
    _pendingResetPresentation = false;
    _lastSpawnAttempt = null;
    _spawnGen++;
    idleTeardownDelay = defaultIdleTeardownDelay;
    _cancelRespawnTimer();
    _cancelIdleTeardownTimer();
    await _closeClient();
    await _closeServer();
    _shuttingDown = false;
  }

  /// 仅启动本机回环 IPC 服务（供单测直接验证真实 WebSocket 通信）。
  @visibleForTesting
  Future<({int port, String token})> startServerForTest() async {
    _shuttingDown = false;
    await _ensureServerStarted();
    return (port: _server!.port, token: _token);
  }

  Future<void> syncState(IslandRemoteSnapshot snapshot) async {
    if (_testSyncHook != null) {
      _latestSnapshot = snapshot;
      await _testSyncHook!(snapshot);
      return;
    }
    if (_shuttingDown) return;
    final allowRealHost = isQingyaDesktop && Platform.isWindows;
    if (!allowRealHost && _server == null) return;

    _latestSnapshot = snapshot;
    if (snapshot.resetPresentation) {
      _pendingResetPresentation = true;
    }

    if (!snapshot.enabled) {
      _spawnGen++;
      _cancelIdleTeardownTimer();
      await _stopChildProcess(keepServer: false);
      return;
    }

    // 主窗在前台（灵动岛不可见）时绝不预拉起子进程；若子进程仍在运行，先发隐藏态并在短延迟后回收，
    // 让主窗前台运行期保持单进程零额外内存与线程开销。
    if (!snapshot.visible) {
      _cancelRespawnTimer();
      if (_client != null) {
        _flushLatestSnapshotToClient();
        _scheduleIdleTeardown();
      } else if (_server != null ||
          (allowRealHost && await _nativeIsChildAlive())) {
        _spawnGen++;
        _cancelIdleTeardownTimer();
        await _stopChildProcess(keepServer: false);
      }
      return;
    }

    _cancelIdleTeardownTimer();
    if (!await _ensureServerStarted()) {
      return;
    }
    if (allowRealHost) {
      await _ensureChildAlive(urgent: true);
    }
    _flushLatestSnapshotToClient();
  }

  Future<void> resetPresentation() async {
    if (_testResetHook != null) {
      await _testResetHook!();
      return;
    }
    if (_shuttingDown) return;
    if (!(isQingyaDesktop && Platform.isWindows) && _server == null) return;
    _pendingResetPresentation = true;
    if (_client != null) {
      _sendRaw(<String, dynamic>{'type': 'resetPresentation'});
      _pendingResetPresentation = false;
    }
  }

  Future<String> fetchMainMonitorDevice() async {
    if (!isQingyaDesktop || !Platform.isWindows) return '';
    try {
      final raw = await _processChannel.invokeMethod<String>(
        'getMainMonitorDevice',
      );
      return (raw ?? '').trim();
    } catch (_) {
      return '';
    }
  }

  Future<void> shutdown() async {
    if (_testShutdownHook != null) {
      await _testShutdownHook!();
      return;
    }
    _shuttingDown = true;
    _spawnGen++;
    _latestSnapshot = null;
    _pendingResetPresentation = false;
    _cancelIdleTeardownTimer();
    await _stopChildProcess(keepServer: false);
  }

  Future<bool> _ensureServerStarted() async {
    if (_server != null) return true;
    if (_startingServer) {
      for (var i = 0; i < 30 && _startingServer; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      return _server != null;
    }
    _startingServer = true;
    try {
      _token = _generateToken();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _server = server;
      server.listen(
        _handleHttpRequest,
        onError: (Object err) {
          debugPrint('[IslandProcessHost] server error: $err');
        },
        cancelOnError: false,
      );
      return true;
    } catch (e, st) {
      debugPrint('[IslandProcessHost] bind loopback server failed: $e\n$st');
      return false;
    } finally {
      _startingServer = false;
    }
  }

  Future<void> _handleHttpRequest(HttpRequest req) async {
    try {
      final remote = req.connectionInfo?.remoteAddress;
      final isLoopback = remote != null && remote.isLoopback;
      final pathOk = req.uri.path == '/island';
      final tokenOk =
          _token.isNotEmpty && req.uri.queryParameters['token'] == _token;

      if (!isLoopback ||
          !pathOk ||
          !tokenOk ||
          !WebSocketTransformer.isUpgradeRequest(req)) {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }

      final ws = await WebSocketTransformer.upgrade(req);
      ws.pingInterval = const Duration(seconds: 5);
      await _attachClient(ws);
    } catch (e) {
      debugPrint('[IslandProcessHost] upgrade failed: $e');
      try {
        req.response.statusCode = HttpStatus.internalServerError;
        await req.response.close();
      } catch (_) {}
    }
  }

  Future<void> _attachClient(WebSocket ws) async {
    _cancelRespawnTimer();
    await _closeClient();
    _client = ws;
    _clientSub = ws.listen(
      _handleClientMessage,
      onDone: () {
        if (identical(_client, ws)) {
          _client = null;
          _clientSub = null;
          _scheduleRespawnIfVisible();
        }
      },
      onError: (_) {
        if (identical(_client, ws)) {
          _client = null;
          _clientSub = null;
          _scheduleRespawnIfVisible();
        }
      },
      cancelOnError: true,
    );
    // 新连上的子进程立即同步最新快照，避免冷启动丢帧。
    _flushLatestSnapshotToClient();
  }

  void _handleClientMessage(dynamic raw) {
    if (raw is! String) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final event = IslandRemoteEvent.fromJson(decoded.cast<String, dynamic>());
      if (event == null) return;
      if (event.type == IslandRemoteEventType.ready) {
        _flushLatestSnapshotToClient();
      }
      if (!_eventsController.isClosed) {
        _eventsController.add(event);
      }
    } catch (e) {
      debugPrint('[IslandProcessHost] bad client message: $e');
    }
  }

  void _flushLatestSnapshotToClient() {
    final ws = _client;
    final snap = _latestSnapshot;
    if (ws == null || snap == null) return;

    final effective = _pendingResetPresentation && !snap.resetPresentation
        ? snap.copyWith(resetPresentation: true)
        : snap;
    _sendRaw(<String, dynamic>{
      'type': 'state',
      'data': effective.toJson(),
    });
    _pendingResetPresentation = false;
    if (snap.resetPresentation) {
      _latestSnapshot = snap.copyWith(resetPresentation: false);
    }
  }

  void _sendRaw(Map<String, dynamic> payload) {
    final ws = _client;
    if (ws == null) return;
    try {
      ws.add(jsonEncode(payload));
    } catch (e) {
      debugPrint('[IslandProcessHost] send failed: $e');
    }
  }

  Future<void> _ensureChildAlive({required bool urgent}) async {
    if (_client != null || _spawningChild || _shuttingDown) return;
    final port = _server?.port;
    if (port == null || port <= 0 || _token.isEmpty) return;

    final alive = await _nativeIsChildAlive();
    final now = DateTime.now();
    if (alive) {
      // 子进程启动超过 6 秒仍未连上回环通信，视为异常卡死，回收后重启。
      final stuck = _lastSpawnAttempt != null &&
          now.difference(_lastSpawnAttempt!) >= const Duration(seconds: 6);
      if (!stuck) return;
      try {
        await _processChannel.invokeMethod<bool>('terminateIslandProcess');
      } catch (_) {}
    }

    final minCooldown =
        urgent ? const Duration(milliseconds: 800) : const Duration(seconds: 3);
    if (!alive &&
        _lastSpawnAttempt != null &&
        now.difference(_lastSpawnAttempt!) < minCooldown) {
      return;
    }

    _spawningChild = true;
    _lastSpawnAttempt = now;
    final spawnGen = _spawnGen;
    try {
      final ok = await _processChannel.invokeMethod<bool>(
        'spawnIslandProcess',
        <String, Object>{
          'port': port,
          'token': _token,
        },
      );
      if (ok != true) {
        debugPrint(
          '[IslandProcessHost] spawnIslandProcess returned $ok (port=$port)',
        );
      } else {
        // 竞态防护：若子进程拉起期间灵动岛已被关闭或主窗回到前台，立即回收避免孤儿进程残留。
        final latest = _latestSnapshot;
        final stillNeeded = !_shuttingDown &&
            spawnGen == _spawnGen &&
            latest != null &&
            latest.enabled &&
            latest.visible;
        if (!stillNeeded) {
          try {
            await _processChannel.invokeMethod<bool>('terminateIslandProcess');
          } catch (_) {}
        }
      }
    } catch (e) {
      debugPrint('[IslandProcessHost] spawnIslandProcess failed: $e');
    } finally {
      _spawningChild = false;
    }
  }

  Future<bool> _nativeIsChildAlive() async {
    try {
      final res = await _processChannel.invokeMethod<bool>(
        'isIslandProcessAlive',
      );
      return res == true;
    } catch (_) {
      return false;
    }
  }

  void _cancelRespawnTimer() {
    _respawnTimer?.cancel();
    _respawnTimer = null;
  }

  void _cancelIdleTeardownTimer() {
    _idleTeardownTimer?.cancel();
    _idleTeardownTimer = null;
  }

  void _scheduleIdleTeardown() {
    if (_shuttingDown) return;
    _idleTeardownTimer?.cancel();
    _idleTeardownTimer = Timer(idleTeardownDelay, () {
      _idleTeardownTimer = null;
      if (_shuttingDown) return;
      final latest = _latestSnapshot;
      if (latest != null && latest.enabled && latest.visible) return;
      _spawnGen++;
      unawaited(_stopChildProcess(keepServer: false));
    });
  }

  void _scheduleRespawnIfVisible() {
    if (_shuttingDown || _client != null) return;
    final snap = _latestSnapshot;
    if (snap == null || !snap.enabled || !snap.visible) return;
    if (!(isQingyaDesktop && Platform.isWindows)) return;
    _respawnTimer?.cancel();
    _respawnTimer = Timer(const Duration(milliseconds: 800), () {
      _respawnTimer = null;
      if (_shuttingDown || _client != null) return;
      final latest = _latestSnapshot;
      if (latest == null || !latest.enabled || !latest.visible) return;
      unawaited(_ensureChildAlive(urgent: true));
    });
  }

  Future<void> _stopChildProcess({required bool keepServer}) async {
    _cancelRespawnTimer();
    _cancelIdleTeardownTimer();
    if (_client != null) {
      _sendRaw(<String, dynamic>{'type': 'shutdown'});
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
    await _closeClient();
    if (!keepServer) {
      await _closeServer();
    }
    if (Platform.isWindows) {
      try {
        await _processChannel.invokeMethod<bool>('terminateIslandProcess');
      } catch (_) {}
    }
  }

  Future<void> _closeClient() async {
    final sub = _clientSub;
    final ws = _client;
    _clientSub = null;
    _client = null;
    if (sub != null) {
      try {
        await sub.cancel();
      } catch (_) {}
    }
    if (ws != null) {
      try {
        await ws.close();
      } catch (_) {}
    }
  }

  Future<void> _closeServer() async {
    final server = _server;
    _server = null;
    if (server != null) {
      try {
        await server.close(force: true);
      } catch (_) {}
    }
  }

  static String _generateToken() {
    final rng = Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    final buf = StringBuffer();
    for (final b in bytes) {
      buf.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }
}
