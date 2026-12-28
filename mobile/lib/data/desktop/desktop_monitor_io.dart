import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../domain/models.dart';
import '../update/app_update_service.dart';
import 'desktop_monitor_state.dart';

export 'desktop_monitor_state.dart';

/// 负责在 Windows / Linux 桌面端自动托管内置 `qingya` 单二进制子进程，
/// 支持「在线模式监测托管（`qingya monitor`）」与「本地模式单进程内置服务端（`qingya local`）」双态切换与数据隔离，
/// 并在首次启用时自动停用旧的独立采集器服务。
class DesktopMonitorController {
  DesktopMonitorController._() {
    final localDir = _supported ? _resolveLocalDataDir() : '';
    final dbPath = _supported && localDir.isNotEmpty
        ? '$localDir${Platform.pathSeparator}$_localDbFileName'
        : '';
    _state = DesktopMonitorState(
      supported: _supported,
      statusLabel: _supported ? '等待配置服务' : '当前平台不支持内置监测端',
      localDataDir: localDir,
      localDbPath: dbPath,
    );
  }

  static final DesktopMonitorController instance = DesktopMonitorController._();

  static const String defaultLocalListenAddr = '127.0.0.1:29135';
  static const String _localDbFileName = 'qingya-local.db';
  static const String _localReadyFileName = 'local-server.ready.json';
  static const String _localMonitorConfigFileName = 'local-monitor.json';
  static const String _localSecretFileName = 'local-secret.key';

  static bool get _supported =>
      !kIsWeb && (Platform.isWindows || Platform.isLinux);

  final StreamController<DesktopMonitorState> _controller =
      StreamController<DesktopMonitorState>.broadcast();

  late DesktopMonitorState _state;

  DesktopMonitorState get state => _state;
  Stream<DesktopMonitorState> get stateStream => _controller.stream;

  /// 本地模式独立数据目录路径（即使尚未切入本地模式也可供设置页展示与打开）。
  String get localDataDirPath => _supported ? _resolveLocalDataDir() : '';

  /// 本地模式 SQLite 数据库文件路径。
  String get localDbPath {
    final dir = localDataDirPath;
    if (dir.isEmpty) return '';
    return '$dir${Platform.pathSeparator}$_localDbFileName';
  }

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
  int _opSeq = 0;
  Future<void>? _activeOp;

  @visibleForTesting
  static const int maxConsecutiveExit43 = 2;

  void _emit(DesktopMonitorState next) {
    if (_state == next) return;
    _state = next;
    if (!_controller.isClosed) {
      _controller.add(next);
    }
  }

  @visibleForTesting
  void debugSetStateForTest(DesktopMonitorState next) {
    _emit(next);
  }

  /// 串行化启停与模式切换操作，避免并发 apply 导致进程竞态或 MCP 端口冲突；
  /// 空闲时清空句柄，避免跨 Zone（如测试 FakeAsync 与真实 Zone 混用）残留旧 Future。
  Future<void> _enqueue(Future<void> Function(int opSeq) task) async {
    final seq = ++_opSeq;
    _restartTimer?.cancel();
    _restartTimer = null;

    final prev = _activeOp;
    final completer = Completer<void>();
    _activeOp = completer.future;

    try {
      if (prev != null) {
        await prev.catchError((_) {});
      }
      if (seq == _opSeq) {
        await task(seq);
      }
    } finally {
      if (identical(_activeOp, completer.future)) {
        _activeOp = null;
      }
      if (!completer.isCompleted) {
        completer.complete();
      }
    }
  }

  /// 计算当前配置对应的托管签名，确保 online <-> local 或凭据变化时必然触发干净切换。
  @visibleForTesting
  static String computeModeSignature(
    AppSettings settings, {
    String localDataDir = '',
  }) {
    if (settings.demoMode) return 'demo';
    if (settings.isLocalMode) {
      return 'local|${localDataDir.trim()}';
    }
    if (!settings.desktopMonitorEnabled) return 'online:disabled';
    final baseUrl = settings.baseUrl.trim();
    final apiKey = settings.apiKey.trim();
    if (baseUrl.isEmpty || apiKey.isEmpty) return 'online:unconfigured';
    return 'online|$baseUrl|$apiKey';
  }

  /// 根据最新设置启动、重载或停止内置监测端（兼容在线模式与桌面本地模式）。
  Future<void> apply(AppSettings settings) {
    _lastSettings = settings;
    if (!_supported) return Future<void>.value();
    return _enqueue((opSeq) => _applyInternal(settings, opSeq));
  }

  Future<void> _applyInternal(AppSettings settings, int opSeq) async {
    if (opSeq != _opSeq) return;

    if (settings.demoMode) {
      _activeSignature = '';
      await _stopChild(
        statusLabel: '演示模式已暂停',
        localServerMode: false,
        clearError: true,
      );
      return;
    }

    // 本地模式始终运行内置单进程服务端+监测端，不受在线模式的 desktopMonitorEnabled 开关限制。
    if (settings.isLocalMode) {
      final localDir = _resolveLocalDataDir();
      final sig = computeModeSignature(settings, localDataDir: localDir);
      if (_proc != null &&
          _activeSignature == sig &&
          _state.localServerMode &&
          _state.localServerReady) {
        return;
      }
      await _startOrReloadLocal(
        localDir: localDir,
        signature: sig,
        opSeq: opSeq,
      );
      return;
    }

    if (!settings.desktopMonitorEnabled) {
      _activeSignature = '';
      await _stopChild(
        statusLabel: '已在设置中关闭',
        localServerMode: false,
        clearError: true,
      );
      return;
    }
    final baseUrl = settings.baseUrl.trim();
    final apiKey = settings.apiKey.trim();
    if (baseUrl.isEmpty || apiKey.isEmpty) {
      _activeSignature = '';
      await _stopChild(
        statusLabel: '等待配置服务',
        localServerMode: false,
        clearError: true,
      );
      return;
    }

    final sig = computeModeSignature(settings);
    if (_proc != null &&
        _activeSignature == sig &&
        !_state.localServerMode) {
      return;
    }

    await _startOrReloadOnline(
      baseUrl: baseUrl,
      apiKey: apiKey,
      signature: sig,
      opSeq: opSeq,
    );
  }

  /// 手动重启本机内置监测端 / 本地服务。
  Future<void> restart() {
    if (!_supported) return Future<void>.value();
    return _enqueue((opSeq) async {
      final s = _lastSettings;
      if (s == null || opSeq != _opSeq) return;
      _activeSignature = '';
      _consecutiveExit43 = 0;
      await _stopChild(
        statusLabel: s.isLocalMode ? '正在重启本地服务…' : '正在重启…',
        localServerMode: s.isLocalMode,
        clearError: true,
      );
      if (opSeq != _opSeq) return;
      await _applyInternal(s, opSeq);
    });
  }

  /// 退出应用时调用，确保子进程干净退出。
  Future<void> stop() {
    if (!_supported) return Future<void>.value();
    return _enqueue((opSeq) async {
      _activeSignature = '';
      await _stopChild(statusLabel: '已停止', localServerMode: false);
    });
  }

  /// 在系统文件管理器中打开本地模式独立数据目录（若不存在则先创建）。
  Future<bool> openLocalDataDir() async {
    if (!_supported) return false;
    final dirPath = localDataDirPath;
    if (dirPath.isEmpty) return false;
    try {
      final dir = Directory(dirPath);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      if (Platform.isWindows) {
        await Process.start(
          'explorer',
          [dirPath],
          mode: ProcessStartMode.detached,
        );
        return true;
      }
      if (Platform.isLinux) {
        await Process.start(
          'xdg-open',
          [dirPath],
          mode: ProcessStartMode.detached,
        );
        return true;
      }
      return false;
    } catch (e) {
      debugPrint('[DesktopMonitor] openLocalDataDir failed: $e');
      return false;
    }
  }

  Future<void> _startOrReloadOnline({
    required String baseUrl,
    required String apiKey,
    required String signature,
    required int opSeq,
  }) async {
    await _stopChild(
      statusLabel: '启动中…',
      localServerMode: false,
      clearError: true,
    );
    if (opSeq != _opSeq) return;

    final bundledPath = await _resolveBundledBinary();
    final binPath = await _prepareRunnableBinary(bundledPath);
    if (opSeq != _opSeq) return;
    if (binPath == null) {
      _emit(
        _state.copyWith(
          running: false,
          clearPid: true,
          binaryPath: '',
          localServerMode: false,
          localServerReady: false,
          localBaseUrl: '',
          localApiKey: '',
          statusLabel: '未找到内置监测端二进制',
          lastError: '安装包目录中未包含 bin/qingya 可执行文件',
        ),
      );
      return;
    }

    if (!_legacyCleaned) {
      await _cleanupLegacyStandaloneMonitor();
      _legacyCleaned = true;
    }
    if (opSeq != _opSeq) return;

    final synced = await _syncManagedConfig(
      baseUrl: baseUrl,
      apiKey: apiKey,
    );
    if (opSeq != _opSeq) return;
    final cfgPath = synced.path;
    final machineId = synced.machineId;

    _stopping = false;
    _activeSignature = signature;

    try {
      final proc = await Process.start(
        binPath,
        buildOnlineMonitorArgs(configPath: cfgPath),
        workingDirectory: File(binPath).parent.path,
        environment: const {
          'QINGYA_SUPERVISED': '1',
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
          localServerMode: false,
          localServerReady: false,
          localBaseUrl: '',
          localApiKey: '',
          statusLabel: '运行中 · PID ${proc.pid}',
          clearError: true,
        ),
      );

      unawaited(_watchExit(proc, signature, isLocalMode: false));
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
            localServerMode: false,
            localServerReady: false,
            localBaseUrl: '',
            localApiKey: '',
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
          localServerMode: false,
          localServerReady: false,
          localBaseUrl: '',
          localApiKey: '',
          statusLabel: '启动失败',
          lastError: '$e',
        ),
      );
      _scheduleRetry(signature);
    }
  }

  /// 本地模式启动流程：完全隔离数据目录、生成稳定本地密钥、拉起 `qingya local` 并轮询就绪文件。
  Future<void> _startOrReloadLocal({
    required String localDir,
    required String signature,
    required int opSeq,
  }) async {
    final sep = Platform.pathSeparator;
    final defaultDbPath = '$localDir$sep$_localDbFileName';
    await _stopChild(
      statusLabel: '本地服务启动中…',
      localServerMode: true,
      localDataDir: localDir,
      localDbPath: defaultDbPath,
      clearError: true,
    );
    if (opSeq != _opSeq) return;

    final bundledPath = await _resolveBundledBinary();
    final binPath = await _prepareRunnableBinary(bundledPath);
    if (opSeq != _opSeq) return;
    if (binPath == null) {
      _emit(
        _state.copyWith(
          running: false,
          clearPid: true,
          binaryPath: '',
          localServerMode: true,
          localServerReady: false,
          localBaseUrl: '',
          localApiKey: '',
          localDataDir: localDir,
          localDbPath: defaultDbPath,
          statusLabel: '未找到内置本地服务组件',
          lastError: '安装包目录中未包含 bin/qingya 可执行文件',
        ),
      );
      return;
    }

    if (!_legacyCleaned) {
      await _cleanupLegacyStandaloneMonitor();
      _legacyCleaned = true;
    }
    if (opSeq != _opSeq) return;

    final String localSecret;
    final ({String path, String machineId, String dbPath, String readyFilePath})
        synced;
    try {
      localSecret = await ensureLocalSecretAt(localDir);
      final legacyIdentity = await _readLegacyStandaloneIdentity();
      synced = await syncLocalConfigAt(
        localDir: localDir,
        localSecret: localSecret,
        platform: Platform.isWindows ? 'windows' : 'linux',
        defaultHostName: _defaultDesktopHostName(),
        legacyMachineId: legacyIdentity.machineId,
        legacyMachineName: legacyIdentity.machineName,
      );
    } catch (e) {
      _emit(
        _state.copyWith(
          running: false,
          clearPid: true,
          binaryPath: binPath,
          localServerMode: true,
          localServerReady: false,
          localBaseUrl: '',
          localApiKey: '',
          localDataDir: localDir,
          localDbPath: defaultDbPath,
          statusLabel: '初始化本地服务配置失败',
          lastError: '$e',
        ),
      );
      return;
    }
    if (opSeq != _opSeq) return;

    final cfgPath = synced.path;
    final machineId = synced.machineId;
    final dbPath = synced.dbPath;
    final readyFilePath = synced.readyFilePath;

    // 启动前先清除遗留的就绪文件，防止读到旧进程信息。
    try {
      final staleReady = File(readyFilePath);
      if (await staleReady.exists()) {
        await staleReady.delete();
      }
    } catch (_) {}

    final args = buildLocalServerArgs(
      dbPath: dbPath,
      readyFilePath: readyFilePath,
      configPath: cfgPath,
    );

    _stopping = false;
    _activeSignature = signature;

    try {
      final proc = await Process.start(
        binPath,
        args,
        workingDirectory: File(binPath).parent.path,
        environment: const {
          'QINGYA_SUPERVISED': '1',
          'AGENT_STATUS_SUPERVISED': '1',
        },
        runInShell: false,
      );
      _proc = proc;
      _activeBinPath = binPath;
      _lastStartedAt = DateTime.now();

      var exitedBeforeReady = false;
      int? earlyExitCode;
      unawaited(
        proc.exitCode.then((code) {
          exitedBeforeReady = true;
          earlyExitCode = code;
        }),
      );

      unawaited(
        proc.stdout.transform(utf8.decoder).listen((line) {
          debugPrint('[DesktopLocalServer stdout] ${line.trimRight()}');
        }).asFuture<void>().catchError((_) {}),
      );
      unawaited(
        proc.stderr.transform(utf8.decoder).listen((line) {
          debugPrint('[DesktopLocalServer stderr] ${line.trimRight()}');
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
          localServerMode: true,
          localServerReady: false,
          localBaseUrl: '',
          localApiKey: '',
          localDataDir: localDir,
          localDbPath: dbPath,
          statusLabel: '本地服务启动中…',
          clearError: true,
        ),
      );

      final ready = await waitForLocalServerReady(
        readyFilePath: readyFilePath,
        expectedPid: proc.pid,
        hasChildExited: () => exitedBeforeReady,
        isCancelled: () => _stopping || _opSeq != opSeq,
      );

      if (_stopping || _opSeq != opSeq) {
        if (_proc == proc) {
          _proc = null;
          await _terminateProcess(proc);
        }
        return;
      }

      if (ready == null) {
        if (_proc == proc) {
          _proc = null;
          if (!exitedBeforeReady) {
            await _terminateProcess(proc);
          }
        }
        _consecutiveFailures++;
        final err = exitedBeforeReady
            ? '本地服务进程提前退出（退出码 ${earlyExitCode ?? -1}）'
            : '等待本地服务就绪超时（12 秒），请检查端口权限或安全软件拦截';
        _emit(
          _state.copyWith(
            running: false,
            clearPid: true,
            machineId: machineId,
            binaryPath: binPath,
            configPath: cfgPath,
            localServerMode: true,
            localServerReady: false,
            localBaseUrl: '',
            localApiKey: '',
            localDataDir: localDir,
            localDbPath: dbPath,
            statusLabel: '本地服务启动失败',
            lastError: err,
          ),
        );
        _scheduleRetry(signature);
        return;
      }

      _consecutiveFailures = 0;
      _emit(
        _state.copyWith(
          running: true,
          pid: proc.pid,
          machineId:
              ready.machineId.isNotEmpty ? ready.machineId : machineId,
          binaryPath: binPath,
          configPath: cfgPath,
          legacyCleaned: _legacyCleaned,
          localServerMode: true,
          localServerReady: true,
          localBaseUrl: ready.baseUrl,
          localApiKey: localSecret,
          localDataDir: localDir,
          localDbPath: ready.dbPath.isNotEmpty ? ready.dbPath : dbPath,
          statusLabel: '本地服务运行中 · PID ${proc.pid}',
          clearError: true,
        ),
      );

      unawaited(_watchExit(proc, signature, isLocalMode: true));
    } catch (e) {
      _proc = null;
      _consecutiveFailures++;
      _emit(
        _state.copyWith(
          running: false,
          clearPid: true,
          machineId: machineId,
          binaryPath: binPath,
          configPath: cfgPath,
          localServerMode: true,
          localServerReady: false,
          localBaseUrl: '',
          localApiKey: '',
          localDataDir: localDir,
          localDbPath: dbPath,
          statusLabel: '本地服务启动失败',
          lastError: '$e',
        ),
      );
      _scheduleRetry(signature);
    }
  }

  Future<void> _watchExit(
    Process proc,
    String signature, {
    required bool isLocalMode,
  }) async {
    final code = await proc.exitCode;
    if (_proc != proc) return;
    _proc = null;

    if (_stopping || _activeSignature != signature) {
      return;
    }

    if (isLocalMode) {
      _consecutiveFailures++;
      _emit(
        _state.copyWith(
          running: false,
          clearPid: true,
          localServerMode: true,
          localServerReady: false,
          localBaseUrl: '',
          localApiKey: '',
          statusLabel: code == 0 ? '本地服务已退出，正在重启…' : '本地服务异常退出（$code），准备自动重启',
          lastError: code == 0 ? null : '本地服务进程退出码 $code',
          clearError: code == 0,
        ),
      );
      _scheduleRetry(signature);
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

  Future<void> _terminateProcess(Process proc) async {
    try {
      proc.kill(ProcessSignal.sigterm);
      // 给予充足排空窗口（最多 5 秒），确保内置 MCP 网关优雅退出并释放本地 18790 端口。
      await proc.exitCode.timeout(
        const Duration(seconds: 5),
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

  Future<void> _stopChild({
    required String statusLabel,
    bool? localServerMode,
    String? localDataDir,
    String? localDbPath,
    bool clearError = false,
  }) async {
    _stopping = true;
    _restartTimer?.cancel();
    _restartTimer = null;
    final wasLocalMode = _state.localServerMode;
    final proc = _proc;
    _proc = null;
    if (proc != null) {
      await _terminateProcess(proc);
    }
    if (wasLocalMode) {
      // 若子进程被强制结束，尽力清理遗留的就绪文件，避免误读旧端口。
      try {
        final dir = _state.localDataDir.isNotEmpty
            ? _state.localDataDir
            : _resolveLocalDataDir();
        if (dir.isNotEmpty) {
          final readyFile =
              File('$dir${Platform.pathSeparator}$_localReadyFileName');
          if (await readyFile.exists()) {
            await readyFile.delete();
          }
        }
      } catch (_) {}
    }
    _emit(
      _state.copyWith(
        running: false,
        clearPid: true,
        localServerMode: localServerMode ?? false,
        localServerReady: false,
        localBaseUrl: '',
        localApiKey: '',
        localDataDir: localDataDir,
        localDbPath: localDbPath,
        statusLabel: statusLabel,
        clearError: clearError,
      ),
    );
  }

  Future<String?> _resolveBundledBinary() async {
    final selfPath = File(Platform.resolvedExecutable).absolute.path;
    for (final envKey in const [
      'QINGYA_BUNDLED_BINARY',
      'AGENT_STATUS_BUNDLED_MONITOR',
    ]) {
      final envOverride = Platform.environment[envKey];
      if (envOverride != null && envOverride.trim().isNotEmpty) {
        final f = File(envOverride.trim());
        if (await f.exists() && f.absolute.path != selfPath) {
          return f.path;
        }
      }
    }
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final sep = Platform.pathSeparator;
    final binName = Platform.isWindows ? 'qingya.exe' : 'qingya';
    // 注意：Windows/Linux GUI 主程序本身也名为 qingya[.exe]，内置后端仅位于 bin/ 子目录，严禁匹配到自身可执行文件。
    final candidates = <String>[
      '$exeDir${sep}bin$sep$binName',
    ];
    for (final p in candidates) {
      final f = File(p);
      if (f.absolute.path != selfPath && await f.exists()) {
        return f.path;
      }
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
    final binName = Platform.isWindows ? 'qingya.exe' : 'qingya';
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
      // 预检失败（缺失或 --version 异常）时优先回滚备份，而不是被安装包旧版静默覆盖。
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

  /// 解析本地模式独立数据目录：
  /// - Windows: `%LOCALAPPDATA%\Qingya\local`
  /// - Linux: `${XDG_DATA_HOME:-$HOME/.local/share}/qingya/local`
  String _resolveLocalDataDir() => resolveLocalDataDirFor(
        isWindows: Platform.isWindows,
        environment: Platform.environment,
        pathSeparator: Platform.pathSeparator,
      );

  @visibleForTesting
  static String resolveLocalDataDirFor({
    required bool isWindows,
    required Map<String, String> environment,
    String? pathSeparator,
  }) {
    final sep = pathSeparator ?? (isWindows ? '\\' : '/');
    if (isWindows) {
      final localAppRaw = (environment['LOCALAPPDATA'] ?? '').trim();
      final userProfile = (environment['USERPROFILE'] ?? '').trim();
      final localApp = localAppRaw.isNotEmpty
          ? localAppRaw
          : (userProfile.isNotEmpty
              ? '$userProfile${sep}AppData${sep}Local'
              : '');
      if (localApp.isEmpty) return '';
      return '$localApp${sep}Qingya${sep}local';
    }
    final xdgDataRaw = (environment['XDG_DATA_HOME'] ?? '').trim();
    final home = (environment['HOME'] ?? '').trim();
    final dataHome = xdgDataRaw.isNotEmpty
        ? xdgDataRaw
        : (home.isNotEmpty ? '$home$sep.local${sep}share' : '');
    if (dataHome.isEmpty) return '';
    return '$dataHome${sep}qingya${sep}local';
  }

  /// 生成 48 位小写十六进制安全随机本地密钥（24 字节）。
  @visibleForTesting
  static String generateLocalSecretHex([Random? random]) {
    final rng = random ?? Random.secure();
    final buf = StringBuffer();
    for (var i = 0; i < 24; i++) {
      buf.write(rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }

  /// 首次生成并持久化本地模式稳定密钥（`<localDir>/local-secret.key`，非 Windows chmod 0600），
  /// 保障跨重启后本地 SQLite 中的 MCP 加密凭据可持续加解密。
  @visibleForTesting
  static Future<String> ensureLocalSecretAt(
    String localDir, {
    bool? isWindows,
    Random? random,
  }) async {
    final win = isWindows ?? Platform.isWindows;
    final dir = Directory(localDir);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
      if (!win) {
        await _runQuietStatic('chmod', ['0700', localDir]);
      }
    }
    final sep = Platform.pathSeparator;
    final secretFile = File('$localDir$sep$_localSecretFileName');
    if (await secretFile.exists()) {
      try {
        final existing = (await secretFile.readAsString()).trim();
        if (existing.length >= 16 && !RegExp(r'\s').hasMatch(existing)) {
          return existing;
        }
      } catch (_) {}
    }
    final secret = generateLocalSecretHex(random);
    final tmpFile = File('${secretFile.path}.tmp');
    await tmpFile.writeAsString('$secret\n', flush: true);
    if (!win) {
      await _runQuietStatic('chmod', ['0600', tmpFile.path]);
    }
    await tmpFile.rename(secretFile.path);
    if (!win) {
      await _runQuietStatic('chmod', ['0600', secretFile.path]);
    }
    return secret;
  }

  /// 旧版配置未显式写入 `usage_enabled` 时按默认开启回填；显式关闭保持不变。
  @visibleForTesting
  static void ensureUsageCollectionDefault(Map<String, dynamic> doc) {
    if (!doc.containsKey('usage_enabled')) {
      doc['usage_enabled'] = true;
    }
  }

  /// 确保托管与本地监测配置默认开启技能管理与远程探测，同时保留用户显式关闭配置。
  @visibleForTesting
  static void ensureSkillsSyncDefault(Map<String, dynamic> doc) {
    if (!doc.containsKey('skills_enabled')) {
      doc['skills_enabled'] = true;
    }
  }

  /// 生成本地模式完全隔离的 `local-monitor.json` 配置（绝不触碰 `~/.agent-status/`）。
  @visibleForTesting
  static Future<
      ({
        String path,
        String machineId,
        String dbPath,
        String readyFilePath,
      })> syncLocalConfigAt({
    required String localDir,
    required String localSecret,
    required String platform,
    required String defaultHostName,
    String legacyMachineId = '',
    String legacyMachineName = '',
    bool? isWindows,
  }) async {
    final win = isWindows ?? Platform.isWindows;
    final dir = Directory(localDir);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
      if (!win) {
        await _runQuietStatic('chmod', ['0700', localDir]);
      }
    }
    final sep = Platform.pathSeparator;
    final cfgFile = File('$localDir$sep$_localMonitorConfigFileName');
    final dbPath = '$localDir$sep$_localDbFileName';
    final readyFilePath = '$localDir$sep$_localReadyFileName';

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

    // server_url 留空，由 `qingya local` 绑定回环监听端口后在内存中回填。
    doc['server_url'] = '';
    doc['key'] = localSecret.trim();
    if ((doc['machine_name'] ?? '').toString().trim().isEmpty) {
      doc['machine_name'] = legacyMachineName.trim().isNotEmpty
          ? legacyMachineName.trim()
          : defaultHostName;
    }
    if ((doc['machine_id'] ?? '').toString().trim().isEmpty) {
      doc['machine_id'] = legacyMachineId.trim().isNotEmpty
          ? legacyMachineId.trim()
          : doc['machine_name'];
    }
    doc['platform'] = platform;
    doc['usage_state_file'] = '$localDir${sep}usage-cursors.json';
    doc['quota_state_file'] = '$localDir${sep}quota-cache.json';
    doc['mcp_data_dir'] = '$localDir${sep}mcp';
    ensureUsageCollectionDefault(doc);
    ensureSkillsSyncDefault(doc);

    final encoded = const JsonEncoder.withIndent('  ').convert(doc);
    final tmpFile = File('${cfgFile.path}.tmp');
    await tmpFile.writeAsString('$encoded\n', flush: true);
    if (!win) {
      await _runQuietStatic('chmod', ['0600', tmpFile.path]);
    }
    await tmpFile.rename(cfgFile.path);
    if (!win) {
      await _runQuietStatic('chmod', ['0600', cfgFile.path]);
    }
    return (
      path: cfgFile.path,
      machineId: (doc['machine_id'] ?? '').toString().trim(),
      dbPath: dbPath,
      readyFilePath: readyFilePath,
    );
  }

  /// 构造在线模式常驻采集端命令行参数（与 Rust `qingya monitor` clap 子命令一致）。
  @visibleForTesting
  static List<String> buildOnlineMonitorArgs({
    required String configPath,
  }) {
    return <String>[
      'monitor',
      '--config',
      configPath,
    ];
  }

  /// 构造本地模式单进程命令行参数（与 Rust `qingya local` clap 子命令一致）。
  @visibleForTesting
  static List<String> buildLocalServerArgs({
    required String dbPath,
    required String readyFilePath,
    required String configPath,
    String listenAddr = defaultLocalListenAddr,
  }) {
    return <String>[
      'local',
      '--addr',
      listenAddr,
      '--db',
      dbPath,
      '--ready-file',
      readyFilePath,
      '--config',
      configPath,
    ];
  }

  /// 解析并校验 `local-server.ready.json`：必须匹配子进程 PID 且指向合法回环 HTTP 地址。
  @visibleForTesting
  static LocalServerReadyInfo? parseReadyFileContent(
    String raw, {
    required int expectedPid,
  }) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final map = decoded.cast<String, dynamic>();
      final pidRaw = map['pid'];
      final pid = pidRaw is int
          ? pidRaw
          : (pidRaw is num ? pidRaw.toInt() : int.tryParse('$pidRaw'));
      if (pid == null || pid <= 0 || pid != expectedPid) return null;

      var baseUrl = '${map['base_url'] ?? ''}'.trim();
      while (baseUrl.endsWith('/')) {
        baseUrl = baseUrl.substring(0, baseUrl.length - 1);
      }
      if (baseUrl.isEmpty) return null;
      final uri = Uri.tryParse(baseUrl);
      if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
        return null;
      }
      final host = uri.host.trim().toLowerCase();
      final isLoopback =
          host == '127.0.0.1' || host == 'localhost' || host == '::1';
      if (!isLoopback) return null;

      final rawStartedAtMs = map['started_at_ms'];
      final startedAtMs = rawStartedAtMs is num
          ? rawStartedAtMs.toInt()
          : (int.tryParse('$rawStartedAtMs') ?? 0);

      return LocalServerReadyInfo(
        pid: pid,
        baseUrl: baseUrl,
        listenAddr: '${map['listen_addr'] ?? ''}'.trim(),
        dbPath: '${map['db_path'] ?? ''}'.trim(),
        machineId: '${map['machine_id'] ?? ''}'.trim(),
        version: '${map['version'] ?? ''}'.trim(),
        startedAt: '${map['started_at'] ?? ''}'.trim(),
        startedAtMs: startedAtMs,
      );
    } catch (_) {
      return null;
    }
  }

  /// 轮询等待本地服务端写入就绪文件（默认每 80ms 检查一次，最长 12 秒），子进程提前退出或取消时立即中止。
  @visibleForTesting
  static Future<LocalServerReadyInfo?> waitForLocalServerReady({
    required String readyFilePath,
    required int expectedPid,
    required bool Function() hasChildExited,
    bool Function()? isCancelled,
    Duration timeout = const Duration(seconds: 12),
    Duration pollInterval = const Duration(milliseconds: 80),
  }) async {
    final deadline = DateTime.now().add(timeout);
    final file = File(readyFilePath);
    while (true) {
      if (isCancelled?.call() == true) return null;
      if (await file.exists()) {
        try {
          final raw = await file.readAsString();
          final parsed =
              parseReadyFileContent(raw, expectedPid: expectedPid);
          if (parsed != null) return parsed;
        } catch (_) {}
      }
      if (hasChildExited()) return null;
      if (!DateTime.now().isBefore(deadline)) return null;
      await Future<void>.delayed(pollInterval);
    }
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
    final bundledVer = parseProbedVersionOutput(await probe(bundledPath));
    final stagedVer = parseProbedVersionOutput(await probe(stagedPath));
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

  /// 解析 `qingya --version` 输出（`clap` 格式如 `qingya 2.0.0`，兼容裸版本号 `2.0.0` / `v2.0.0`）。
  @visibleForTesting
  static String parseProbedVersionOutput(String raw) {
    final firstLine = raw
        .split(RegExp(r'\r?\n'))
        .map((line) => line.trim())
        .firstWhere((line) => line.isNotEmpty, orElse: () => '');
    if (firstLine.isEmpty) return '';
    final parts = firstLine.split(RegExp(r'\s+'));
    if (parts.length >= 2 &&
        parts.first.toLowerCase().startsWith('qingya')) {
      return parts.sublist(1).join(' ').trim();
    }
    return firstLine;
  }

  Future<String> _probeBinaryVersion(String path) =>
      _probeBinaryVersionStatic(path);

  static Future<String> _probeBinaryVersionStatic(String path) async {
    try {
      final res = await Process.run(
        path,
        const ['--version'],
        runInShell: false,
      ).timeout(const Duration(seconds: 3));
      if (res.exitCode != 0) return '';
      return parseProbedVersionOutput('${res.stdout}');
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
    ensureUsageCollectionDefault(doc);
    ensureSkillsSyncDefault(doc);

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
