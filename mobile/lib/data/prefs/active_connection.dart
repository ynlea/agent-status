import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models.dart';
import '../desktop/desktop_monitor.dart';
import 'settings_store.dart';

/// 当前生效的数据连接快照（统一封装在线模式、桌面本地模式与演示模式）。
@immutable
class ActiveConnection {
  const ActiveConnection({
    required this.mode,
    this.demoMode = false,
    this.baseUrl = '',
    this.apiKey = '',
    this.isReady = false,
    this.isStarting = false,
    this.error,
    this.localDataDir = '',
    this.localDbPath = '',
    this.localMachineId = '',
  });

  final ConnectionMode mode;
  final bool demoMode;
  final String baseUrl;
  final String apiKey;
  final bool isReady;
  final bool isStarting;
  final String? error;
  final String localDataDir;
  final String localDbPath;
  final String localMachineId;

  bool get isLocalMode => !demoMode && mode == ConnectionMode.local;
  bool get isOnlineMode => !demoMode && mode == ConnectionMode.online;

  /// 是否已具备可发起真实 REST / WebSocket 请求的端点凭据。
  bool get canRequestApi =>
      !demoMode &&
      isReady &&
      baseUrl.trim().isNotEmpty &&
      apiKey.trim().isNotEmpty;

  /// 是否已处于可用配置态（含演示模式、本地模式与已配置的在线模式）。
  bool get isConfigured => demoMode || isLocalMode || canRequestApi;

  /// 缓存作用域标识：严格隔离 demo / local / online 三种环境的数据缓存。
  String get cacheScope {
    if (demoMode) return 'demo';
    if (isLocalMode) {
      final dir = localDataDir.trim();
      return dir.isNotEmpty ? 'local:$dir' : 'local:${baseUrl.trim()}';
    }
    return 'online:${baseUrl.trim()}';
  }

  /// 有效端点指纹：区分在线、本地启动中、本地错误与本地就绪态，驱动全部仓库同步重置、报错退出或重连。
  String get endpointKey {
    if (demoMode) return 'demo';
    if (!isReady) {
      if (isLocalMode) {
        return isStarting
            ? 'local:starting'
            : 'local:error:${(error ?? '').trim()}';
      }
      return 'online:unconfigured';
    }
    return '${mode.storageValue}:${baseUrl.trim()}|${apiKey.trim()}';
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ActiveConnection &&
          other.mode == mode &&
          other.demoMode == demoMode &&
          other.baseUrl == baseUrl &&
          other.apiKey == apiKey &&
          other.isReady == isReady &&
          other.isStarting == isStarting &&
          other.error == error &&
          other.localDataDir == localDataDir &&
          other.localDbPath == localDbPath &&
          other.localMachineId == localMachineId;

  @override
  int get hashCode => Object.hash(
        mode,
        demoMode,
        baseUrl,
        apiKey,
        isReady,
        isStarting,
        error,
        localDataDir,
        localDbPath,
        localMachineId,
      );
}

/// 同步首帧状态并订阅桌面端内置监测/本地服务运行态流，避免 StreamProvider 首帧 loading 闪烁。
class DesktopMonitorStateNotifier extends StateNotifier<DesktopMonitorState> {
  DesktopMonitorStateNotifier({
    required DesktopMonitorState initial,
    required Stream<DesktopMonitorState> stream,
  }) : super(initial) {
    _sub = stream.listen((next) {
      if (mounted) state = next;
    });
  }

  factory DesktopMonitorStateNotifier.fromController(
    DesktopMonitorController controller,
  ) {
    return DesktopMonitorStateNotifier(
      initial: controller.state,
      stream: controller.stateStream,
    );
  }

  StreamSubscription<DesktopMonitorState>? _sub;

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    super.dispose();
  }
}

/// 桌面内置监测端 / 本地单进程服务端状态快照 Provider。
final desktopMonitorStateProvider = StateNotifierProvider<
    DesktopMonitorStateNotifier, DesktopMonitorState>((ref) {
  return DesktopMonitorStateNotifier.fromController(
    DesktopMonitorController.instance,
  );
});

/// 综合设置与桌面本地服务状态，解析当前唯一生效的连接端点。
ActiveConnection resolveActiveConnection({
  required AppSettings settings,
  required DesktopMonitorState monitorState,
}) {
  if (settings.demoMode) {
    return ActiveConnection(
      mode: settings.connectionMode,
      demoMode: true,
      isReady: true,
      localDataDir: monitorState.localDataDir,
      localDbPath: monitorState.localDbPath,
      localMachineId: monitorState.machineId,
    );
  }
  if (settings.isLocalMode) {
    final baseUrl = monitorState.localBaseUrl.trim();
    final apiKey = monitorState.localApiKey.trim();
    final ready = monitorState.localServerMode &&
        monitorState.localServerReady &&
        baseUrl.isNotEmpty &&
        apiKey.isNotEmpty;
    final err = ready ? null : monitorState.lastError;
    final hasErr = err != null && err.trim().isNotEmpty;
    return ActiveConnection(
      mode: ConnectionMode.local,
      demoMode: false,
      baseUrl: ready ? baseUrl : '',
      apiKey: ready ? apiKey : '',
      isReady: ready,
      isStarting: !ready && !hasErr,
      error: hasErr ? err : null,
      localDataDir: monitorState.localDataDir,
      localDbPath: monitorState.localDbPath,
      localMachineId: monitorState.machineId,
    );
  }
  final baseUrl = settings.baseUrl.trim();
  final apiKey = settings.apiKey.trim();
  final ready = settings.hasOnlineCredentials;
  return ActiveConnection(
    mode: ConnectionMode.online,
    demoMode: false,
    baseUrl: baseUrl,
    apiKey: apiKey,
    isReady: ready,
    isStarting: false,
    localDataDir: monitorState.localDataDir,
    localDbPath: monitorState.localDbPath,
    localMachineId: monitorState.machineId,
  );
}

/// 全局当前生效连接 Provider（供全部 Repository / WS / 桌面控制器统一订阅）。
final activeConnectionProvider = Provider<ActiveConnection>((ref) {
  final settings = ref.watch(settingsProvider);
  final monitorState = ref.watch(desktopMonitorStateProvider);
  return resolveActiveConnection(
    settings: settings,
    monitorState: monitorState,
  );
});
