import 'dart:async';

import 'island_ipc_models.dart';

/// Web / 非 IO 平台的灵动岛子进程 IPC 客户端空实现。
class IslandIpcClient {
  IslandIpcClient({required this.port, required this.token});

  final int port;
  final String token;

  Stream<IslandRemoteSnapshot> get snapshots => const Stream.empty();
  Stream<void> get resetRequests => const Stream.empty();
  Stream<void> get shutdownRequests => const Stream.empty();
  Stream<void> get disconnected => const Stream.empty();
  IslandRemoteSnapshot? get latestSnapshot => null;
  bool get isShutdownRequested => false;
  bool get isDisconnected => false;

  Future<bool> connect({
    int maxAttempts = 20,
    Duration retryDelay = const Duration(milliseconds: 120),
  }) async =>
      false;
  void sendReady() {}
  void sendOpenMain() {}
  void sendOpenSession({
    required String machineId,
    required String agent,
    required String sessionId,
  }) {}
  void sendAnnouncementFinished({required bool dismissed}) {}
  void sendCloseIsland() {}
  Future<void> dispose() async {}
}
