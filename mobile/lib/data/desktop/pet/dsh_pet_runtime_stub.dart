import 'dart:async';

import '../../../domain/models.dart';
import 'dsh_pet_client.dart';

/// 托管桌宠运行包生命周期状态。
enum DshPetRuntimePhase {
  unsupported,
  notInstalled,
  downloading,
  extracting,
  installedStopped,
  starting,
  running,
  error,
}

/// 托管桌宠状态快照（供设置页与插件适配器消费）。
class DshPetRuntimeState {
  const DshPetRuntimeState({
    this.supported = false,
    this.phase = DshPetRuntimePhase.unsupported,
    this.statusLabel = '当前平台不支持桌面宠物托管',
    this.installedVersion = '',
    this.targetReleaseTag = 'pet-runtime-v0.4.12',
    this.downloadProgress,
    this.port,
    this.pid,
    this.runtimeDir = '',
    this.homeDir = '',
    this.lastError,
    this.externalMode = false,
  });

  final bool supported;
  final DshPetRuntimePhase phase;
  final String statusLabel;
  final String installedVersion;
  final String targetReleaseTag;
  final double? downloadProgress;
  final int? port;
  final int? pid;
  final String runtimeDir;
  final String homeDir;
  final String? lastError;
  final bool externalMode;

  bool get isInstalled => installedVersion.isNotEmpty;
  bool get isRunning => phase == DshPetRuntimePhase.running;
  bool get isBusy =>
      phase == DshPetRuntimePhase.downloading ||
      phase == DshPetRuntimePhase.extracting ||
      phase == DshPetRuntimePhase.starting;

  DshPetRuntimeState copyWith({
    bool? supported,
    DshPetRuntimePhase? phase,
    String? statusLabel,
    String? installedVersion,
    String? targetReleaseTag,
    double? downloadProgress,
    bool clearProgress = false,
    int? port,
    bool clearPort = false,
    int? pid,
    bool clearPid = false,
    String? runtimeDir,
    String? homeDir,
    String? lastError,
    bool clearError = false,
    bool? externalMode,
  }) {
    return DshPetRuntimeState(
      supported: supported ?? this.supported,
      phase: phase ?? this.phase,
      statusLabel: statusLabel ?? this.statusLabel,
      installedVersion: installedVersion ?? this.installedVersion,
      targetReleaseTag: targetReleaseTag ?? this.targetReleaseTag,
      downloadProgress:
          clearProgress ? null : (downloadProgress ?? this.downloadProgress),
      port: clearPort ? null : (port ?? this.port),
      pid: clearPid ? null : (pid ?? this.pid),
      runtimeDir: runtimeDir ?? this.runtimeDir,
      homeDir: homeDir ?? this.homeDir,
      lastError: clearError ? null : (lastError ?? this.lastError),
      externalMode: externalMode ?? this.externalMode,
    );
  }
}

/// 非桌面平台占位管理器（Web / Android 安全编译）。
class DshPetRuntimeManager {
  DshPetRuntimeManager._();

  static final DshPetRuntimeManager instance = DshPetRuntimeManager._();

  static const String defaultReleaseRepo = 'ynlea/agent-status';
  static const String defaultReleaseTag = 'pet-runtime-v0.4.12';

  final StreamController<DshPetRuntimeState> _controller =
      StreamController<DshPetRuntimeState>.broadcast();

  DshPetRuntimeState get state => const DshPetRuntimeState();
  Stream<DshPetRuntimeState> get stateStream => _controller.stream;
  DshPetConnection? get connection => null;

  Future<void> refreshStatus([AppSettings? settings]) async {}
  Future<bool> installRuntime({AppSettings? settings, String? releaseTag}) async =>
      false;
  void cancelDownload() {}
  Future<DshPetConnection?> ensureStarted(AppSettings settings) async => null;
  Future<DshPetConnection?> restart(AppSettings settings) async => null;
  Future<void> stop() async {}
  Future<void> uninstallRuntime() async {}
}
