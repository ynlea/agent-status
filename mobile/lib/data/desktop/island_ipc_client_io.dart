import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'island_ipc_models.dart';

/// 独立灵动岛子进程侧的本机回环 WebSocket 客户端。
class IslandIpcClient {
  IslandIpcClient({required this.port, required this.token});

  final int port;
  final String token;

  final _snapshots = StreamController<IslandRemoteSnapshot>.broadcast();
  final _resets = StreamController<void>.broadcast();
  final _shutdowns = StreamController<void>.broadcast();
  final _disconnected = StreamController<void>.broadcast();

  HttpClient? _httpClient;
  WebSocket? _ws;
  StreamSubscription<dynamic>? _sub;
  bool _disposed = false;
  IslandRemoteSnapshot? _latestSnapshot;
  bool _shutdownPending = false;
  bool _disconnectedFlag = false;

  Stream<IslandRemoteSnapshot> get snapshots => _snapshots.stream;
  Stream<void> get resetRequests => _resets.stream;
  Stream<void> get shutdownRequests => _shutdowns.stream;
  Stream<void> get disconnected => _disconnected.stream;
  IslandRemoteSnapshot? get latestSnapshot => _latestSnapshot;
  bool get isShutdownRequested => _shutdownPending;
  bool get isDisconnected => _disconnectedFlag;

  Future<bool> connect({
    int maxAttempts = 20,
    Duration retryDelay = const Duration(milliseconds: 120),
  }) async {
    if (_disposed || port <= 0 || token.isEmpty) return false;
    final uri = Uri(
      scheme: 'ws',
      host: InternetAddress.loopbackIPv4.address,
      port: port,
      path: '/island',
      queryParameters: {'token': token},
    ).toString();

    // 本机回环 IPC 必须强制直连，避免系统 HTTP_PROXY / Clash 等代理劫持 127.0.0.1 导致子进程无法连通。
    final httpClient = HttpClient()..findProxy = (_) => 'DIRECT';
    _httpClient?.close(force: true);
    _httpClient = httpClient;

    for (var attempt = 0; attempt < maxAttempts && !_disposed; attempt++) {
      try {
        final ws = await WebSocket.connect(
          uri,
          customClient: httpClient,
        ).timeout(const Duration(seconds: 2));
        if (_disposed) {
          await ws.close();
          return false;
        }
        ws.pingInterval = const Duration(seconds: 5);
        _ws = ws;
        _sub = ws.listen(
          _onMessage,
          onDone: _onDisconnected,
          onError: (_) => _onDisconnected(),
          cancelOnError: true,
        );
        sendReady();
        return true;
      } catch (_) {
        if (attempt + 1 < maxAttempts) {
          await Future<void>.delayed(retryDelay);
        }
      }
    }
    if (identical(_httpClient, httpClient)) {
      _httpClient = null;
    }
    httpClient.close(force: true);
    return false;
  }

  void _onMessage(dynamic raw) {
    if (_disposed || raw is! String) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final map = decoded.cast<String, dynamic>();
      final type = '${map['type'] ?? ''}'.trim();
      switch (type) {
        case 'state':
          final data = map['data'];
          if (data is Map && !_snapshots.isClosed) {
            final snap =
                IslandRemoteSnapshot.fromJson(data.cast<String, dynamic>());
            _latestSnapshot = snap;
            _snapshots.add(snap);
          }
          break;
        case 'resetPresentation':
          if (!_resets.isClosed) _resets.add(null);
          break;
        case 'shutdown':
          _shutdownPending = true;
          if (!_shutdowns.isClosed) _shutdowns.add(null);
          break;
      }
    } catch (e) {
      debugPrint('[IslandIpcClient] bad message: $e');
    }
  }

  void _onDisconnected() {
    _ws = null;
    _sub = null;
    _disconnectedFlag = true;
    if (!_disposed && !_disconnected.isClosed) {
      _disconnected.add(null);
    }
  }

  void _send(IslandRemoteEvent event) {
    final ws = _ws;
    if (ws == null || _disposed) return;
    try {
      ws.add(jsonEncode(event.toJson()));
    } catch (e) {
      debugPrint('[IslandIpcClient] send failed: $e');
    }
  }

  void sendReady() => _send(
        const IslandRemoteEvent(type: IslandRemoteEventType.ready),
      );

  void sendOpenMain() => _send(
        const IslandRemoteEvent(type: IslandRemoteEventType.openMain),
      );

  void sendOpenSession({
    required String machineId,
    required String agent,
    required String sessionId,
  }) {
    _send(
      IslandRemoteEvent(
        type: IslandRemoteEventType.openSession,
        machineId: machineId,
        agent: agent,
        sessionId: sessionId,
      ),
    );
  }

  void sendAnnouncementFinished({required bool dismissed}) {
    _send(
      IslandRemoteEvent(
        type: IslandRemoteEventType.announcementFinished,
        dismissed: dismissed,
      ),
    );
  }

  void sendCloseIsland() => _send(
        const IslandRemoteEvent(type: IslandRemoteEventType.closeIsland),
      );

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final sub = _sub;
    final ws = _ws;
    final httpClient = _httpClient;
    _sub = null;
    _ws = null;
    _httpClient = null;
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
    httpClient?.close(force: true);
    await _snapshots.close();
    await _resets.close();
    await _shutdowns.close();
    await _disconnected.close();
  }
}
