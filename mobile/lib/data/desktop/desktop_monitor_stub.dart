import 'dart:async';

import '../../domain/models.dart';
import 'desktop_monitor_state.dart';

export 'desktop_monitor_state.dart';

class DesktopMonitorController {
  DesktopMonitorController._();

  static final DesktopMonitorController instance = DesktopMonitorController._();
  static const String defaultLocalListenAddr = '127.0.0.1:29135';

  final StreamController<DesktopMonitorState> _controller =
      StreamController<DesktopMonitorState>.broadcast();

  DesktopMonitorState get state => const DesktopMonitorState(
        supported: false,
        statusLabel: '当前平台不支持内置监测端',
      );
  Stream<DesktopMonitorState> get stateStream => _controller.stream;

  String get localDataDirPath => '';
  String get localDbPath => '';

  bool isLocalMachine(String machineId) => false;

  Future<void> apply(AppSettings settings) async {}
  Future<void> restart() async {}
  Future<void> stop() async {}
  Future<bool> openLocalDataDir() async => false;
}
