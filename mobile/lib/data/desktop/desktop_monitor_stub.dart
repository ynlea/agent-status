import 'dart:async';

import '../../domain/models.dart';

/// 桌面端内置监测进程状态快照（Web/非 IO 平台占位实现）。
class DesktopMonitorState {
  const DesktopMonitorState({
    this.supported = false,
    this.running = false,
    this.statusLabel = '当前平台不支持内置监测端',
    this.machineId = '',
    this.binaryPath = '',
    this.configPath = '',
    this.pid,
    this.legacyCleaned = false,
    this.lastError,
  });

  final bool supported;
  final bool running;
  final String statusLabel;
  final String machineId;
  final String binaryPath;
  final String configPath;
  final int? pid;
  final bool legacyCleaned;
  final String? lastError;
}

class DesktopMonitorController {
  DesktopMonitorController._();

  static final DesktopMonitorController instance = DesktopMonitorController._();

  final StreamController<DesktopMonitorState> _controller =
      StreamController<DesktopMonitorState>.broadcast();

  DesktopMonitorState get state => const DesktopMonitorState();
  Stream<DesktopMonitorState> get stateStream => _controller.stream;

  bool isLocalMachine(String machineId) => false;

  Future<void> apply(AppSettings settings) async {}
  Future<void> restart() async {}
  Future<void> stop() async {}
}
