import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../domain/models.dart';
import '../update/app_update_service.dart';

/// 桌面端内置监测进程状态快照（Windows / Linux）。
class DesktopMonitorState {
  const DesktopMonitorState({
    this.supported = true,
    this.running = false,
    this.statusLabel = '未启动',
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
    );
  }
}

/// 负责在 Windows / Linux 桌面端自动托管内置 agent-status-monitor 进程，
/// 同步 App 连接配置，并在首次启用时自动停用旧的独立采集器服务。
class DesktopMonitorController {
  DesktopMonitorController._();

  static final DesktopMonitorController instance = DesktopMonitorController._();

  static bool get _supported =>
      !kIsWeb && (Platform.isWindows || Platform.isLinux);

  final StreamController<DesktopMonitorState> _controller =
      StreamController<DesktopMonitorState>.broadcast();

  DesktopMonitorState _state = DesktopMonitorState(
    supported: _supported,
    statusLabel: _supported ? '等待配置服务' : '当前平台不支持内置监测端',
  );

  DesktopMonitorState get state => _state;
  Stream<DesktopMonitorState> get stateStream => _controller.stream;

  /// 判断指定 machineId 是否对应当前桌面端托管的本机内置监测设备。
  bool isLocalMachine(String machineId) {
    if (!_supported) return false;
    final target = machineId.trim();
    if (target.isEmpty) return false;
    final current = _state.machineId.trim();
    if (current.isNotEmpty) {
      return current == target;
    }
    final host = _defaultDesktopHostName();
    return host.isNotEmpty && host == target;
  }

  Process? _proc;
  Timer? _restartTimer;
  AppSettings? _lastSettings;
  String _activeSignature = '';
  bool _stopping = false;
  bool _legacyCleaned = false;
  int _consecutiveFailures = 0;
  DateTime? _lastStartedAt;
  int _upgradeFastCrashes = 0;
  int _consecutiveExit43 = 0;
  String _activeBinPath = '';

  @visibleForTesting
  static const int maxConsecutiveExit43 = 2;

  void _emit(DesktopMonitorState next) {
    _state = next;
    if (!_controller.isClosed) {
      _controller.add(next);
    }
  }

  /// 根据最新设置启动、重载或停止内置监测端。
  Future<void> apply(AppSettings settings) async {
    _lastSettings = settings;
    if (!_supported) return;

    if (settings.demoMode) {
      await _stopChild(statusLabel: '演示模式已暂停');
      return;
    }
    if (!settings.desktopMonitorEnabled) {
      await _stopChild(statusLabel: '已在设置中关闭');
      return;
    }
    final baseUrl = settings.baseUrl.trim();
    final apiKey = settings.apiKey.trim();
    if (baseUrl.isEmpty || apiKey.isEmpty) {
      await _stopChild(statusLabel: '等待配置服务');
      return;
    }

    final sig = '$baseUrl|$apiKey';
    if (_proc != null && _activeSignature == sig) {
      return;
    }

    await _startOrReload(baseUrl: baseUrl, apiKey: apiKey, signature: sig);
  }

  /// 手动重启本机内置监测端。
  Future<void> restart() async {
    if (!_supported) return;
    final s = _lastSettings;
    if (s == null) return;
    _activeSignature = '';
    _consecutiveExit43 = 0;
    await _stopChild(statusLabel: '正在重启…');
    await apply(s);
  }

  /// 退出应用时调用，确保子进程干净退出。
  Future<void> stop() async {
    if (!_supported) return;
    await _stopChild(statusLabel: '已停止');
  }

  Future<void> _startOrReload({
    required String baseUrl,
    required String apiKey,
    required String signature,
  }) async {
    await _stopChild(statusLabel: '启动中…');

    final bundledPath = await _resolveBundledBinary();
    final binPath = await _prepareRunnableBinary(bundledPath);
    if (binPath == null) {
      _emit(
        _state.copyWith(
          running: false,
          clearPid: true,
          binaryPath: '',
          statusLabel: '未找到内置监测端二进制',
          lastError: '安装包目录中未包含 agent-status-monitor 可执行文件',
        ),
      );
      return;
    }

    if (!_legacyCleaned) {
      await _cleanupLegacyStandaloneMonitor();
      _legacyCleaned = true;
    }

    final synced = await _syncManagedConfig(
      baseUrl: baseUrl,
      apiKey: apiKey,
    );
    final cfgPath = synced.path;
    final machineId = synced.machineId;

    _stopping = false;
    _activeSignature = signature;

    try {
      final proc = await Process.start(
        binPath,
        ['-config', cfgPath],
        workingDirectory: File(binPath).parent.path,
        environment: const {
          'AGENT_STATUS_SUPERVISED': '1',
        },
        runInShell: false,
      );
      _proc = proc;
      _activeBinPath = binPath;
      _lastStartedAt = DateTime.now();
      _consecutiveFailures = 0;

      // 异步排空标准输出/错误流，防止管道写满阻塞子进程。
      unawaited(
        proc.stdout.transform(utf8.decoder).listen((line) {
          debugPrint('[DesktopMonitor stdout] ${line.trimRight()}');
        }).asFuture<void>().catchError((_) {}),
      );
      unawaited(
        proc.stderr.transform(utf8.decoder).listen((line) {
          debugPrint('[DesktopMonitor stderr] ${line.trimRight()}');
        }).asFuture<void>().catchError((_) {}),
      );

      _emit(
        _state.copyWith(
          running: true,
          pid: proc.pid,
          machineId: machineId,
          binaryPath: binPath,
          configPath: cfgPath,
          legacyCleaned: _legacyCleaned,
          statusLabel: '运行中 · PID ${proc.pid}',
          clearError: true,
        ),
      );

      unawaited(_watchExit(proc, signature));
    } catch (e) {
      _proc = null;
      if (await _tryRollbackAfterUpgradeFailure(binPath, '启动新版本失败: $e')) {
        _emit(
          _state.copyWith(
            running: false,
            clearPid: true,
            machineId: machineId,
            binaryPath: binPath,
            configPath: cfgPath,
            statusLabel: '新版本启动失败，已自动回滚旧版',
            lastError: '$e',
          ),
        );
        _activeSignature = '';
        _restartTimer?.cancel();
        _restartTimer = Timer(const Duration(milliseconds: 600), () {
          final s = _lastSettings;
          if (!_stopping && s != null) {
            unawaited(apply(s));
          }
        });
        return;
      }
      _emit(
        _state.copyWith(
          running: false,
          clearPid: true,
          machineId: machineId,
          binaryPath: binPath,
          configPath: cfgPath,
          statusLabel: '启动失败',
          lastError: '$e',
        ),
      );
      _scheduleRetry(signature);
    }
  }

  Future<void> _watchExit(Process proc, String signature) async {
    final code = await proc.exitCode;
    if (_proc != proc) return;
    _proc = null;

    if (_stopping || _activeSignature != signature) {
      return;
    }

    // 退出码 0 常见于远程 self_update 替换完二进制后主动优雅退出，立即拉起新版本。
    if (code == 0) {
      _consecutiveFailures = 0;
      _upgradeFastCrashes = 0;
      _consecutiveExit43 = 0;
      _emit(
        _state.copyWith(
          running: false,
          clearPid: true,
          statusLabel: '正在重启新版本…',
          clearError: true,
        ),
      );
      _restartTimer?.cancel();
      _restartTimer = Timer(const Duration(milliseconds: 600), () {
        final s = _lastSettings;
        if (!_stopping && s != null) {
          _activeSignature = '';
          unawaited(apply(s));
        }
      });
      return;
    }

    final uptime = _lastStartedAt == null
        ? const Duration(minutes: 1)
        : DateTime.now().difference(_lastStartedAt!);

    // 退出码 43 表示新版本已在内部完成自动回滚，立即重启还原后的旧版本；
    // 若短时间内连续多次返回 43，则转入指数退避，防止无限快速死循环。
    if (code == 43) {
      final decision = evaluateExit43(
        consecutiveExit43: _consecutiveExit43,
        uptime: uptime,
      );
      _consecutiveExit43 = decision.nextConsecutiveExit43;
      _upgradeFastCrashes = 0;
      if (decision.fastRestart) {
        _consecutiveFailures = 0;
        _emit(
          _state.copyWith(
            running: false,
            clearPid: true,
            statusLabel: '升级异常已回滚，正在恢复旧版本…',
            clearError: true,
          ),
        );
        _restartTimer?.cancel();
        _restartTimer = Timer(const Duration(milliseconds: 500), () {
          final s = _lastSettings;
          if (!_stopping && s != null) {
            _activeSignature = '';
            unawaited(apply(s));
          }
        });
        return;
      }
      _consecutiveFailures++;
      _emit(
        _state.copyWith(
          running: false,
          clearPid: true,
          statusLabel: '回滚重启过于频繁，已退避重试',
          lastError: '监测进程连续 $_consecutiveExit43 次触发回滚退出（43）',
        ),
      );
      _scheduleRetry(signature);
      return;
    }

    if (uptime.inSeconds >= 25) {
      _consecutiveExit43 = 0;
    }

    if (uptime.inSeconds < 25 && _activeBinPath.isNotEmpty) {
      _upgradeFastCrashes++;
      if (_upgradeFastCrashes >= 2 &&
          await _tryRollbackAfterUpgradeFailure(
            _activeBinPath,
            '新版本启动后连续闪退（退出码 $code），已自动回滚旧版',
          )) {
        _consecutiveFailures = 0;
        _upgradeFastCrashes = 0;
        _emit(
          _state.copyWith(
            running: false,
            clearPid: true,
            statusLabel: '新版本异常，已自动回滚旧版并重启',
            lastError: '监测进程退出码 $code',
          ),
        );
        _restartTimer?.cancel();
        _restartTimer = Timer(const Duration(milliseconds: 600), () {
          final s = _lastSettings;
          if (!_stopping && s != null) {
            _activeSignature = '';
            unawaited(apply(s));
          }
        });
        return;
      }
    } else {
      _upgradeFastCrashes = 0;
    }

    _consecutiveFailures++;
    _emit(
      _state.copyWith(
        running: false,
        clearPid: true,
        statusLabel: '异常退出（$code），准备自动重启',
        lastError: '监测进程退出码 $code',
      ),
    );
    _scheduleRetry(signature);
  }

  /// 评估连续退出码 43 是否仍允许快速重启；超过上限后转为退避，避免死循环。
  @visibleForTesting
  static ({bool fastRestart, int nextConsecutiveExit43}) evaluateExit43({
    required int consecutiveExit43,
    required Duration uptime,
    int maxFastRestarts = maxConsecutiveExit43,
  }) {
    final base = uptime.inSeconds >= 25 ? 0 : consecutiveExit43;
    final next = base + 1;
    return (fastRestart: next <= maxFastRestarts, nextConsecutiveExit43: next);
  }

  /// 读取与可执行文件同级的 `.upgrade.json` 标记；缺失或损坏时返回 null。
  @visibleForTesting
  static Future<Map<String, dynamic>?> readUpgradeMarker(String binPath) async {
    try {
      final markerFile = File('$binPath.upgrade.json');
      if (!await markerFile.exists()) return null;
      final raw = await markerFile.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      return decoded.cast<String, dynamic>();
    } catch (_) {
      return null;
    }
  }

  /// 桌面端托管层兜底回滚：当新版本二进制在进入主循环前就闪退/无法拉起时，
  /// 优先还原 `marker['backup_path']`（回退 `$binPath.bak`），带重命名失败恢复，
  /// 并在 `.upgrade.json` 中标记已回滚，待旧版启动后回报服务端。
  Future<bool> _tryRollbackAfterUpgradeFailure(
    String binPath,
    String reason,
  ) {
    return tryRollbackAfterUpgradeFailure(binPath, reason);
  }

  @visibleForTesting
  static Future<bool> tryRollbackAfterUpgradeFailure(
    String binPath,
    String reason, {
    Future<void> Function(String from, String to)? renameFile,
  }) async {
    Future<void> moveFile(String from, String to) async {
      if (renameFile != null) {
        await renameFile(from, to);
      } else {
        await File(from).rename(to);
      }
    }

    try {
      final markerFile = File('$binPath.upgrade.json');
      final marker = await readUpgradeMarker(binPath);
      if (marker == null || marker['rolled_back'] == true) {
        return false;
      }

      // 优先使用 marker 中记录的 backup_path，未配置或文件不存在时回退至 `$binPath.bak`。
      final configuredBackup = (marker['backup_path'] ?? '').toString().trim();
      File? bakFile;
      if (configuredBackup.isNotEmpty && await File(configuredBackup).exists()) {
        bakFile = File(configuredBackup);
      } else {
        final fallbackBak = File('$binPath.bak');
        if (await fallbackBak.exists()) {
          bakFile = fallbackBak;
        }
      }
      if (bakFile == null) {
        return false;
      }

      final brokenFile = File('$binPath.broken');
      if (await brokenFile.exists()) {
        try {
          await brokenFile.delete();
        } catch (_) {}
      }

      final curFile = File(binPath);
      var movedCurrentAside = false;
      if (await curFile.exists()) {
        await moveFile(curFile.path, brokenFile.path);
        movedCurrentAside = true;
      }

      try {
        await moveFile(bakFile.path, binPath);
      } catch (e) {
        // 备份还原失败时尽力把原文件移回，避免两侧都没有可执行文件。
        if (movedCurrentAside && await brokenFile.exists()) {
          try {
            await moveFile(brokenFile.path, binPath);
          } catch (_) {}
        }
        rethrow;
      }

      if (!Platform.isWindows) {
        await _runQuietStatic('chmod', ['+x', binPath]);
      }

      try {
        if (await brokenFile.exists()) {
          await brokenFile.delete();
        }
      } catch (_) {}

      marker['rolled_back'] = true;
      marker['rollback_err'] = reason;
      final encoded = '${jsonEncode(marker)}\n';
      final tmpMarker = File('${markerFile.path}.tmp');
      try {
        await tmpMarker.writeAsString(encoded, flush: true);
        await tmpMarker.rename(markerFile.path);
      } catch (_) {
        await markerFile.writeAsString(encoded, flush: true);
        try {
          if (await tmpMarker.exists()) {
            await tmpMarker.delete();
          }
        } catch (_) {}
      }
      return true;
    } catch (e) {
      debugPrint('[DesktopMonitor] rollback failed: $e');
      return false;
    }
  }

  void _scheduleRetry(String signature) {
    if (_stopping) return;
    final delaySec = (2 << (_consecutiveFailures.clamp(0, 4))).clamp(2, 30);
    _restartTimer?.cancel();
    _restartTimer = Timer(Duration(seconds: delaySec), () {
      final s = _lastSettings;
      if (!_stopping && s != null && _activeSignature == signature) {
        _activeSignature = '';
        unawaited(apply(s));
      }
    });
  }

  Future<void> _stopChild({required String statusLabel}) async {
    _stopping = true;
    _restartTimer?.cancel();
    _restartTimer = null;
    final proc = _proc;
    _proc = null;
    if (proc != null) {
      try {
        proc.kill(ProcessSignal.sigterm);
        await proc.exitCode.timeout(
          const Duration(seconds: 3),
          onTimeout: () {
            proc.kill(ProcessSignal.sigkill);
            return -1;
          },
        );
      } catch (_) {
        try {
          proc.kill();
        } catch (_) {}
      }
    }
    _emit(
      _state.copyWith(
        running: false,
        clearPid: true,
        statusLabel: statusLabel,
      ),
    );
  }

  Future<String?> _resolveBundledBinary() async {
    final envOverride = Platform.environment['AGENT_STATUS_BUNDLED_MONITOR'];
    if (envOverride != null && envOverride.trim().isNotEmpty) {
      final f = File(envOverride.trim());
      if (await f.exists()) return f.path;
    }
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final sep = Platform.pathSeparator;
    final binName = Platform.isWindows
        ? 'agent-status-monitor.exe'
        : 'agent-status-monitor';
    final candidates = <String>[
      '$exeDir${sep}bin$sep$binName',
      '$exeDir$sep$binName',
    ];
    for (final p in candidates) {
      if (await File(p).exists()) return p;
    }
    return null;
  }

  /// 将随桌面安装包分发的内置监测端同步到用户可写目录运行：
  /// 1) 避免安装到 Program Files 等受保护目录时远程 self_update 无权限替换文件；
  /// 2) 仅在首次运行或安装包自带版本更新时覆盖，绝不降级已远程升级过的新版本；
  /// 3) 存在待验证/待上报回滚的 `.upgrade.json` 时绝不用安装包旧文件静默覆盖，
  ///    若新版本预检失败则先执行备份回滚。
  Future<String?> _prepareRunnableBinary(String? bundledPath) async {
    final sep = Platform.pathSeparator;
    final binName = Platform.isWindows
        ? 'agent-status-monitor.exe'
        : 'agent-status-monitor';
    final stagedDir = _userMonitorBinDir();
    final stagedPath = '$stagedDir$sep$binName';
    return prepareRunnableBinaryAt(
      stagedPath: stagedPath,
      bundledPath: bundledPath,
      probeVersion: _probeBinaryVersion,
      rollback: _tryRollbackAfterUpgradeFailure,
    );
  }

  @visibleForTesting
  static Future<String?> prepareRunnableBinaryAt({
    required String stagedPath,
    required String? bundledPath,
    Future<String> Function(String path)? probeVersion,
    Future<bool> Function(String binPath, String reason)? rollback,
  }) async {
    final probe = probeVersion ?? _probeBinaryVersionStatic;
    final doRollback = rollback ?? tryRollbackAfterUpgradeFailure;
    final stagedFile = File(stagedPath);
    final hasStaged = await stagedFile.exists();

    final marker = await readUpgradeMarker(stagedPath);
    final hasPendingUpgrade = marker != null && marker['rolled_back'] != true;
    final hasRollbackMarker = marker != null && marker['rolled_back'] == true;

    if (hasPendingUpgrade) {
      final stagedVersion = hasStaged ? await probe(stagedPath) : '';
      if (stagedVersion.isNotEmpty) {
        // 新版本待验证期间绝不用安装包内置旧版覆盖，直接启动以完成上线确认。
        return stagedPath;
      }
      // 预检失败（缺失或 -version 异常）时优先回滚备份，而不是被安装包旧版静默覆盖。
      final rolledBack = await doRollback(
        stagedPath,
        '新版本预检失败，已自动回滚旧版',
      );
      if (rolledBack) {
        return stagedPath;
      }
      if (await stagedFile.exists()) {
        return stagedPath;
      }
    } else if (hasRollbackMarker) {
      // 已回滚但尚未向服务端上报回滚结果：保持还原后的旧版启动上报并清理标记。
      if (hasStaged && (await probe(stagedPath)).isNotEmpty) {
        return stagedPath;
      }
    }

    final stagedExistsNow = await stagedFile.exists();
    if (bundledPath == null) {
      return stagedExistsNow ? stagedPath : null;
    }

    try {
      final dir = stagedFile.parent;
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final shouldCopy = !stagedExistsNow ||
          await shouldRefreshStagedBinary(
            bundledPath: bundledPath,
            stagedPath: stagedPath,
            probeVersion: probe,
          );
      if (shouldCopy) {
        final tmpPath = '$stagedPath.stage';
        final tmpFile = File(tmpPath);
        if (await tmpFile.exists()) {
          await tmpFile.delete();
        }
        await File(bundledPath).copy(tmpPath);
        if (!Platform.isWindows) {
          await _runQuietStatic('chmod', ['+x', tmpPath]);
        }
        if (await stagedFile.exists()) {
          await stagedFile.delete();
        }
        await tmpFile.rename(stagedPath);
      }
      return stagedPath;
    } catch (e) {
      debugPrint('[DesktopMonitor] 同步监测端到用户目录失败，回退直接运行: $e');
      return await stagedFile.exists() ? stagedPath : bundledPath;
    }
  }

  String _userMonitorBinDir() {
    final sep = Platform.pathSeparator;
    if (Platform.isWindows) {
      final localApp = Platform.environment['LOCALAPPDATA'] ??
          '${Platform.environment['USERPROFILE'] ?? ''}${sep}AppData${sep}Local';
      return '$localApp${sep}Qingya${sep}bin';
    }
    final xdgData = Platform.environment['XDG_DATA_HOME'] ??
        '${Platform.environment['HOME'] ?? ''}$sep.local${sep}share';
    return '$xdgData${sep}qingya${sep}bin';
  }

  @visibleForTesting
  static Future<bool> shouldRefreshStagedBinary({
    required String bundledPath,
    required String stagedPath,
    Future<String> Function(String path)? probeVersion,
  }) async {
    final probe = probeVersion ?? _probeBinaryVersionStatic;
    final marker = await readUpgradeMarker(stagedPath);
    if (marker != null && marker['rolled_back'] != true) {
      // 存在待验证升级事务时禁止用安装包内置版本覆盖。
      return false;
    }
    final bundledVer = await probe(bundledPath);
    final stagedVer = await probe(stagedPath);
    final semverRe = RegExp(r'^\d+(\.\d+)*$');
    final bNorm = AppUpdateService.normalizeVersion(bundledVer);
    final sNorm = AppUpdateService.normalizeVersion(stagedVer);
    final bValid = semverRe.hasMatch(bNorm);
    final sValid = semverRe.hasMatch(sNorm);

    if (bValid && sValid) {
      return AppUpdateService.compareSemver(bNorm, sNorm) > 0;
    }
    if (bValid && !sValid) {
      return true;
    }
    if (!bValid && sValid) {
      return false;
    }
    try {
      final bStat = await File(bundledPath).stat();
      final sStat = await File(stagedPath).stat();
      return bStat.modified.isAfter(sStat.modified);
    } catch (_) {
      return false;
    }
  }

  Future<String> _probeBinaryVersion(String path) =>
      _probeBinaryVersionStatic(path);

  static Future<String> _probeBinaryVersionStatic(String path) async {
    try {
      final res = await Process.run(
        path,
        const ['-version'],
        runInShell: false,
      ).timeout(const Duration(seconds: 3));
      if (res.exitCode != 0) return '';
      return '${res.stdout}'.trim();
    } catch (_) {
      return '';
    }
  }

  Future<({String path, String machineId})> _syncManagedConfig({
    required String baseUrl,
    required String apiKey,
  }) async {
    final sep = Platform.pathSeparator;
    final String cfgDir;
    if (Platform.isWindows) {
      final localApp = Platform.environment['LOCALAPPDATA'] ??
          '${Platform.environment['USERPROFILE'] ?? ''}${sep}AppData${sep}Local';
      cfgDir = '$localApp${sep}Qingya';
    } else {
      final xdg = Platform.environment['XDG_CONFIG_HOME'] ??
          '${Platform.environment['HOME'] ?? ''}$sep.config';
      cfgDir = '$xdg${sep}qingya';
    }
    final dir = Directory(cfgDir);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final cfgFile = File('$cfgDir${sep}managed-monitor.json');

    // 保留远程 update_usage_config 写入的自定义采集字段，仅同步连接凭据。
    final doc = <String, dynamic>{};
    if (await cfgFile.exists()) {
      try {
        final raw = await cfgFile.readAsString();
        final parsed = jsonDecode(raw);
        if (parsed is Map) {
          doc.addAll(parsed.cast<String, dynamic>());
        }
      } catch (_) {}
    }

    final legacyIdentity = await _readLegacyStandaloneIdentity();
    final host = _defaultDesktopHostName();
    doc['server_url'] = baseUrl.replaceAll(RegExp(r'/+$'), '');
    doc['key'] = apiKey;
    if ((doc['machine_name'] ?? '').toString().trim().isEmpty) {
      doc['machine_name'] = legacyIdentity.machineName.isNotEmpty
          ? legacyIdentity.machineName
          : host;
    }
    if ((doc['machine_id'] ?? '').toString().trim().isEmpty) {
      doc['machine_id'] = legacyIdentity.machineId.isNotEmpty
          ? legacyIdentity.machineId
          : doc['machine_name'];
    }
    doc['platform'] = Platform.isWindows ? 'windows' : 'linux';

    final home = Platform.environment['USERPROFILE'] ??
        Platform.environment['HOME'] ??
        '';
    if (home.isNotEmpty &&
        (doc['usage_state_file'] ?? '').toString().trim().isEmpty) {
      doc['usage_state_file'] =
          '$home$sep.agent-status${sep}usage-cursors.json';
    }

    final encoded = const JsonEncoder.withIndent('  ').convert(doc);
    final tmpFile = File('${cfgFile.path}.tmp');
    await tmpFile.writeAsString('$encoded\n', flush: true);
    await tmpFile.rename(cfgFile.path);
    return (
      path: cfgFile.path,
      machineId: (doc['machine_id'] ?? '').toString().trim(),
    );
  }

  String _defaultDesktopHostName() {
    if (Platform.isWindows) {
      // 与 install.ps1 保持一致，优先使用 COMPUTERNAME，避免与同名 Linux 主机按大小写撞车。
      final computerName = (Platform.environment['COMPUTERNAME'] ?? '').trim();
      if (computerName.isNotEmpty) return computerName;
    }
    final localHost = Platform.localHostname.trim();
    if (localHost.isNotEmpty) return localHost;
    return Platform.isWindows ? 'windows-desktop' : 'linux-desktop';
  }

  /// 读取同机旧版独立监测端配置中的设备标识与名称，确保桌面端无缝沿用原设备而非新造冲突标识。
  Future<({String machineId, String machineName})>
      _readLegacyStandaloneIdentity() async {
    final sep = Platform.pathSeparator;
    final String legacyCfgPath;
    if (Platform.isWindows) {
      final localApp = Platform.environment['LOCALAPPDATA'] ??
          '${Platform.environment['USERPROFILE'] ?? ''}${sep}AppData${sep}Local';
      legacyCfgPath =
          '$localApp${sep}agent-status${sep}config${sep}monitor.json';
    } else {
      final dataHome = Platform.environment['XDG_DATA_HOME'] ??
          '${Platform.environment['HOME'] ?? ''}$sep.local${sep}share';
      legacyCfgPath =
          '$dataHome${sep}agent-status${sep}config${sep}monitor.json';
    }
    try {
      final file = File(legacyCfgPath);
      if (!await file.exists()) {
        return (machineId: '', machineName: '');
      }
      var raw = await file.readAsString();
      if (raw.startsWith('\uFEFF')) raw = raw.substring(1);
      final parsed = jsonDecode(raw);
      if (parsed is Map) {
        final mid = (parsed['machine_id'] ?? '').toString().trim();
        final mname = (parsed['machine_name'] ?? '').toString().trim();
        return (machineId: mid, machineName: mname);
      }
    } catch (_) {}
    return (machineId: '', machineName: '');
  }

  /// 自动停用并清理旧版独立采集器服务（计划任务 / systemd 用户服务 / 旧 PID），避免双采重复上报。
  Future<void> _cleanupLegacyStandaloneMonitor() async {
    try {
      if (Platform.isWindows) {
        await _runQuiet('schtasks', ['/Delete', '/TN', 'AgentStatusMonitor', '/F']);
        // 若无权删除计划任务则降级为禁用，防止旧进程重启后继续双采。
        await _runQuiet('schtasks', ['/Change', '/TN', 'AgentStatusMonitor', '/DISABLE']);
        final localApp = Platform.environment['LOCALAPPDATA'] ?? '';
        if (localApp.isNotEmpty) {
          final sep = Platform.pathSeparator;
          final pidFile =
              File('$localApp${sep}agent-status${sep}state${sep}monitor.pid');
          if (await pidFile.exists()) {
            final pidText = (await pidFile.readAsString()).trim();
            final oldPid = int.tryParse(pidText);
            if (oldPid != null && oldPid > 0) {
              await _runQuiet('taskkill', ['/PID', '$oldPid', '/F']);
            }
            try {
              await pidFile.delete();
            } catch (_) {}
          }
          // 清理旧目录残留进程（绝不误杀当前桌面内置目录的进程）；给 PowerShell 留足冷启动时间。
          final legacyExe =
              '$localApp${sep}agent-status${sep}bin${sep}agent-status-monitor.exe'
                  .replaceAll("'", "''");
          await _runQuiet(
            'powershell',
            [
              '-NoProfile',
              '-NonInteractive',
              '-Command',
              "Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | "
                  "Where-Object { \$_.ExecutablePath -and \$_.ExecutablePath -ieq '$legacyExe' } | "
                  "ForEach-Object { Stop-Process -Id \$_.ProcessId -Force -ErrorAction SilentlyContinue }",
            ],
            timeout: const Duration(seconds: 15),
          );
        }
      } else if (Platform.isLinux) {
        await _runQuiet(
          'systemctl',
          ['--user', 'disable', '--now', 'agent-status-monitor.service'],
        );
        final dataHome = Platform.environment['XDG_DATA_HOME'] ??
            '${Platform.environment['HOME'] ?? ''}/.local/share';
        final pidFile = File('$dataHome/agent-status/state/monitor.pid');
        if (await pidFile.exists()) {
          final oldPid = int.tryParse((await pidFile.readAsString()).trim());
          if (oldPid != null && oldPid > 0) {
            await _runQuiet('kill', ['$oldPid']);
          }
          try {
            await pidFile.delete();
          } catch (_) {}
        }
      }
    } catch (e) {
      debugPrint('[DesktopMonitor] legacy cleanup skipped: $e');
    }
  }

  Future<void> _runQuiet(
    String exe,
    List<String> args, {
    Duration timeout = const Duration(seconds: 5),
  }) =>
      _runQuietStatic(exe, args, timeout: timeout);

  static Future<void> _runQuietStatic(
    String exe,
    List<String> args, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    try {
      await Process.run(exe, args).timeout(timeout);
    } catch (_) {}
  }
}
