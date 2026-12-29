import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models.dart';
import '../api/rest_client.dart';
import '../prefs/active_connection.dart';
import 'release_provider.dart';

class ServerUpgradeStatusInfo {
  const ServerUpgradeStatusInfo({
    this.state = 'idle',
    this.targetVersion = '',
    this.message = '',
    this.progress = 0,
    this.updatedAtMs = 0,
  });

  final String state; // idle | downloading | verifying | restarting | failed
  final String targetVersion;
  final String message;
  final int progress;
  final int updatedAtMs;

  bool get isActive =>
      state == 'downloading' || state == 'verifying' || state == 'restarting';

  bool get isFailed => state == 'failed';

  String get stageLabel => switch (state) {
        'downloading' => '正在下载',
        'verifying' => '正在校验',
        'restarting' => '正在重启',
        'failed' => '升级失败',
        _ => '',
      };

  factory ServerUpgradeStatusInfo.fromJson(Map<String, dynamic> json) {
    return ServerUpgradeStatusInfo(
      state: (json['state'] ?? 'idle').toString(),
      targetVersion: (json['target_version'] ?? '').toString(),
      message: (json['message'] ?? '').toString(),
      progress: (json['progress'] is num) ? (json['progress'] as num).toInt() : 0,
      updatedAtMs: (json['updated_at_ms'] is num)
          ? (json['updated_at_ms'] as num).toInt()
          : 0,
    );
  }
}

class ServerInfoData {
  const ServerInfoData({
    required this.version,
    required this.os,
    required this.arch,
    this.binarySha256 = '',
    this.startedAtMs = 0,
    this.uptimeSec = 0,
    this.machineCount = 0,
    this.onlineMachineCount = 0,
    this.upgradeEnabled = false,
    this.upgrade = const ServerUpgradeStatusInfo(),
  });

  final String version;
  final String os;
  final String arch;
  final String binarySha256;
  final int startedAtMs;
  final int uptimeSec;
  final int machineCount;
  final int onlineMachineCount;
  final bool upgradeEnabled;
  final ServerUpgradeStatusInfo upgrade;

  factory ServerInfoData.fromJson(Map<String, dynamic> json) {
    final rawUpgrade = json['upgrade'];
    return ServerInfoData(
      version: (json['version'] ?? '').toString(),
      os: (json['os'] ?? '').toString(),
      arch: (json['arch'] ?? '').toString(),
      binarySha256: (json['binary_sha256'] ?? '').toString(),
      startedAtMs: (json['started_at_ms'] is num)
          ? (json['started_at_ms'] as num).toInt()
          : 0,
      uptimeSec:
          (json['uptime_sec'] is num) ? (json['uptime_sec'] as num).toInt() : 0,
      machineCount: (json['machine_count'] is num)
          ? (json['machine_count'] as num).toInt()
          : 0,
      onlineMachineCount: (json['online_machine_count'] is num)
          ? (json['online_machine_count'] as num).toInt()
          : 0,
      upgradeEnabled: json['upgrade_enabled'] == true,
      upgrade: rawUpgrade is Map<String, dynamic>
          ? ServerUpgradeStatusInfo.fromJson(rawUpgrade)
          : const ServerUpgradeStatusInfo(),
    );
  }

  /// 将服务端自身信息复用为与监测端一致的升级评估结果。
  MonitorUpgradeEvaluation? evaluateUpgrade(ReleaseInfo? latest) {
    if (latest == null) return null;
    final pseudo = Machine(
      machineId: '__server__',
      machineName: 'center',
      online: true,
      platform: os,
      arch: arch,
      version: version,
      binarySha256: binarySha256,
    );
    return evaluateMonitorUpgrade(pseudo, latest);
  }
}

class ServerInfoState {
  const ServerInfoState({
    this.info,
    this.loading = false,
    this.upgrading = false,
    this.waitingRestart = false,
    this.error,
    this.notice,
  });

  final ServerInfoData? info;
  final bool loading;
  final bool upgrading;
  final bool waitingRestart;
  final String? error;
  final String? notice;

  ServerInfoState copyWith({
    ServerInfoData? info,
    bool? loading,
    bool? upgrading,
    bool? waitingRestart,
    String? error,
    String? notice,
    bool clearError = false,
    bool clearNotice = false,
  }) {
    return ServerInfoState(
      info: info ?? this.info,
      loading: loading ?? this.loading,
      upgrading: upgrading ?? this.upgrading,
      waitingRestart: waitingRestart ?? this.waitingRestart,
      error: clearError ? null : (error ?? this.error),
      notice: clearNotice ? null : (notice ?? this.notice),
    );
  }
}

class ServerInfoNotifier extends StateNotifier<ServerInfoState> {
  ServerInfoNotifier(this._ref) : super(const ServerInfoState()) {
    _ref.listen<ActiveConnection>(activeConnectionProvider, (prev, next) {
      if (prev?.endpointKey != next.endpointKey) {
        _stopPoll();
        state = const ServerInfoState();
        unawaited(refresh());
      }
    });
    unawaited(refresh());
  }

  final Ref _ref;
  Timer? _pollTimer;
  int _pollTicks = 0;
  int _preRestartStartedAt = 0;

  RestClient? _client() {
    final c = _ref.read(activeConnectionProvider);
    if (!c.canRequestApi || c.isLocalMode) return null;
    return RestClient(baseUrl: c.baseUrl, apiKey: c.apiKey);
  }

  Future<void> refresh({bool silent = false}) async {
    final client = _client();
    if (client == null) return;
    if (!silent) {
      state = state.copyWith(loading: true, clearError: true);
    }
    try {
      final info = await client.fetchServerInfo();
      if (!mounted) return;
      final sawRestart = state.waitingRestart &&
          info.startedAtMs > 0 &&
          _preRestartStartedAt > 0 &&
          info.startedAtMs != _preRestartStartedAt;
      state = state.copyWith(
        info: info,
        loading: false,
        upgrading: info.upgrade.isActive,
        waitingRestart: sawRestart ? false : state.waitingRestart,
        clearError: true,
        notice: sawRestart ? '服务端已重启并上线（${_normVer(info.version)}）' : null,
      );
      if (sawRestart || (!info.upgrade.isActive && !state.waitingRestart)) {
        _stopPoll();
      } else if (info.upgrade.isActive) {
        _ensurePoll();
      }
    } catch (e) {
      if (!mounted) return;
      if (state.waitingRestart) {
        // 重启窗口期内短暂断连属于正常现象，继续静默轮询。
        return;
      }
      state = state.copyWith(
        loading: false,
        error: silent ? state.error : e.toString(),
      );
    }
  }

  Future<void> triggerUpgrade({String? targetVersion}) async {
    final client = _client();
    if (client == null) return;
    _preRestartStartedAt = state.info?.startedAtMs ?? 0;
    state = state.copyWith(
      upgrading: true,
      waitingRestart: false,
      clearError: true,
      clearNotice: true,
    );
    try {
      final status = await client.triggerServerUpgrade(
        targetVersion: targetVersion,
      );
      if (!mounted) return;
      final cur = state.info;
      final nextInfo = cur == null
          ? null
          : ServerInfoData(
              version: cur.version,
              os: cur.os,
              arch: cur.arch,
              binarySha256: cur.binarySha256,
              startedAtMs: cur.startedAtMs,
              uptimeSec: cur.uptimeSec,
              machineCount: cur.machineCount,
              onlineMachineCount: cur.onlineMachineCount,
              upgradeEnabled: cur.upgradeEnabled,
              upgrade: status,
            );
      state = state.copyWith(
        info: nextInfo,
        upgrading: status.isActive,
        waitingRestart: status.state == 'restarting',
      );
      if (status.isActive) {
        _ensurePoll();
      }
    } catch (e) {
      if (!mounted) return;
      state = state.copyWith(
        upgrading: false,
        waitingRestart: false,
        error: '触发服务端升级失败：$e',
      );
    }
  }

  void _ensurePoll() {
    if (_pollTimer != null) return;
    _pollTicks = 0;
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      _pollTicks++;
      if (_pollTicks > 60) {
        _stopPoll();
        if (mounted) {
          state = state.copyWith(
            upgrading: false,
            waitingRestart: false,
            error: '等待服务端重启上线超时，请手动刷新确认',
          );
        }
        return;
      }
      final waiting = state.info?.upgrade.state == 'restarting' ||
          state.waitingRestart;
      if (waiting && !state.waitingRestart) {
        state = state.copyWith(waitingRestart: true);
      }
      unawaited(refresh(silent: true));
    });
  }

  void _stopPoll() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _pollTicks = 0;
  }

  @override
  void dispose() {
    _stopPoll();
    super.dispose();
  }
}

String _normVer(String raw) {
  final t = raw.trim();
  if (t.isEmpty) return '';
  return t.startsWith('v') || t.startsWith('V') ? t : 'v$t';
}

final serverInfoProvider =
    StateNotifierProvider<ServerInfoNotifier, ServerInfoState>(
  (ref) => ServerInfoNotifier(ref),
);
