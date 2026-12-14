import 'package:flutter/foundation.dart';

/// 本地单进程服务端就绪文件（`local-server.ready.json`）解析结果。
@immutable
class LocalServerReadyInfo {
  const LocalServerReadyInfo({
    required this.pid,
    required this.baseUrl,
    this.listenAddr = '',
    this.dbPath = '',
    this.machineId = '',
    this.version = '',
    this.startedAtMs = 0,
    this.startedAt = '',
  });

  final int pid;
  final String baseUrl;
  final String listenAddr;
  final String dbPath;
  final String machineId;
  final String version;
  final int startedAtMs;
  final String startedAt;
}

/// 桌面端内置监测进程与本地单进程服务状态快照（IO / Web 共享同一类型定义）。
@immutable
class DesktopMonitorState {
  const DesktopMonitorState({
    this.supported = false,
    this.running = false,
    this.statusLabel = '未启动',
    this.machineId = '',
    this.binaryPath = '',
    this.configPath = '',
    this.pid,
    this.legacyCleaned = false,
    this.lastError,
    this.localServerMode = false,
    this.localServerReady = false,
    this.localBaseUrl = '',
    this.localApiKey = '',
    this.localDataDir = '',
    this.localDbPath = '',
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
  final bool localServerMode;
  final bool localServerReady;
  final String localBaseUrl;
  final String localApiKey;
  final String localDataDir;
  final String localDbPath;

  DesktopMonitorState copyWith({
    bool? supported,
    bool? running,
    String? statusLabel,
    String? machineId,
    String? binaryPath,
    String? configPath,
    int? pid,
    bool clearPid = false,
    bool? legacyCleaned,
    String? lastError,
    bool clearError = false,
    bool? localServerMode,
    bool? localServerReady,
    String? localBaseUrl,
    String? localApiKey,
    String? localDataDir,
    String? localDbPath,
  }) {
    return DesktopMonitorState(
      supported: supported ?? this.supported,
      running: running ?? this.running,
      statusLabel: statusLabel ?? this.statusLabel,
      machineId: machineId ?? this.machineId,
      binaryPath: binaryPath ?? this.binaryPath,
      configPath: configPath ?? this.configPath,
      pid: clearPid ? null : (pid ?? this.pid),
      legacyCleaned: legacyCleaned ?? this.legacyCleaned,
      lastError: clearError ? null : (lastError ?? this.lastError),
      localServerMode: localServerMode ?? this.localServerMode,
      localServerReady: localServerReady ?? this.localServerReady,
      localBaseUrl: localBaseUrl ?? this.localBaseUrl,
      localApiKey: localApiKey ?? this.localApiKey,
      localDataDir: localDataDir ?? this.localDataDir,
      localDbPath: localDbPath ?? this.localDbPath,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DesktopMonitorState &&
          other.supported == supported &&
          other.running == running &&
          other.statusLabel == statusLabel &&
          other.machineId == machineId &&
          other.binaryPath == binaryPath &&
          other.configPath == configPath &&
          other.pid == pid &&
          other.legacyCleaned == legacyCleaned &&
          other.lastError == lastError &&
          other.localServerMode == localServerMode &&
          other.localServerReady == localServerReady &&
          other.localBaseUrl == localBaseUrl &&
          other.localApiKey == localApiKey &&
          other.localDataDir == localDataDir &&
          other.localDbPath == localDbPath;

  @override
  int get hashCode => Object.hash(
        supported,
        running,
        statusLabel,
        machineId,
        binaryPath,
        configPath,
        pid,
        legacyCleaned,
        lastError,
        localServerMode,
        localServerReady,
        localBaseUrl,
        localApiKey,
        localDataDir,
        localDbPath,
      );
}
