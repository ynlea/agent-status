import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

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
    this.supported = true,
    this.phase = DshPetRuntimePhase.notInstalled,
    this.statusLabel = '未安装桌宠运行包',
    this.installedVersion = '',
    this.targetReleaseTag = DshPetRuntimeManager.defaultReleaseTag,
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

/// 解析 `standalone-runtime.json` 后的结构化运行态。
class ParsedStandaloneRuntime {
  const ParsedStandaloneRuntime({
    required this.pid,
    required this.port,
    required this.token,
  });

  final int pid;
  final int port;
  final String token;
}

/// Windows / Linux 桌面端 `dsh-pet` 托管管理器：
///
/// 负责按需下载带最小落盘补丁的绿色包、SHA-256 校验解压、隔离 `DSH_HOME` 启动、
/// 轮询读取 `standalone-runtime.json`（端口与能力令牌）、健康巡检、退避熔断与退出清理。
class DshPetRuntimeManager {
  DshPetRuntimeManager._();

  static final DshPetRuntimeManager instance = DshPetRuntimeManager._();

  static const String defaultReleaseRepo = 'ynlea/agent-status';
  static const String defaultReleaseTag = 'pet-runtime-v0.4.12';
  static const int maxConsecutiveRestarts = 3;

  static bool get _supported =>
      !kIsWeb && (Platform.isWindows || Platform.isLinux);

  final StreamController<DshPetRuntimeState> _controller =
      StreamController<DshPetRuntimeState>.broadcast();

  DshPetRuntimeState _state = DshPetRuntimeState(
    supported: _supported,
    phase: _supported
        ? DshPetRuntimePhase.notInstalled
        : DshPetRuntimePhase.unsupported,
    statusLabel: _supported ? '未安装桌宠运行包' : '当前平台不支持桌面宠物托管',
  );

  DshPetConnection? _connection;
  Process? _proc;
  Timer? _healthTimer;
  Timer? _restartTimer;
  AppSettings? _lastSettings;
  bool _stopping = false;
  bool _cancelRequested = false;
  bool _installing = false;
  int _consecutiveFailures = 0;

  DshPetRuntimeState get state => _state;
  Stream<DshPetRuntimeState> get stateStream => _controller.stream;
  DshPetConnection? get connection => _connection;

  void _emit(DshPetRuntimeState next) {
    _state = next;
    if (!_controller.isClosed) {
      _controller.add(next);
    }
  }

  /// 纯解析函数：校验并解析 `standalone-runtime.json`（供单测复用）。
  static ParsedStandaloneRuntime? parseStandaloneRuntimeJson(String raw) {
    try {
      var text = raw.trim();
      if (text.startsWith('\uFEFF')) text = text.substring(1);
      final parsed = jsonDecode(text);
      if (parsed is! Map) return null;
      final pid = parsed['pid'] is num ? (parsed['pid'] as num).toInt() : 0;
      final port = parsed['port'] is num ? (parsed['port'] as num).toInt() : 0;
      final token = '${parsed['token'] ?? ''}'.trim();
      if (pid <= 0 || port <= 0 || port > 65535 || token.isEmpty) return null;
      return ParsedStandaloneRuntime(pid: pid, port: port, token: token);
    } catch (_) {
      return null;
    }
  }

  /// 纯解析函数：解析 `sha256sums.txt` 映射表。
  static Map<String, String> parseSha256Sums(String raw) {
    final out = <String, String>{};
    for (final line in const LineSplitter().convert(raw)) {
      final trimmed = line.trim();
      if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
      final parts = trimmed.split(RegExp(r'\s+'));
      if (parts.length < 2) continue;
      final hash = parts[0].toLowerCase();
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(hash)) continue;
      var name = parts[1].replaceFirst(RegExp(r'^\*'), '');
      name = name.replaceFirst(RegExp(r'^\./'), '');
      final slash = name.lastIndexOf('/');
      if (slash >= 0) name = name.substring(slash + 1);
      if (name.isNotEmpty) out[name] = hash;
    }
    return out;
  }

  static String get platformAssetName => Platform.isWindows
      ? 'dsh-pet-runtime-windows-amd64.zip'
      : 'dsh-pet-runtime-linux-amd64.tar.gz';

  static String get _platformOs => Platform.isWindows ? 'windows' : 'linux';

  Future<Directory> _basePluginDir() async {
    final support = await getApplicationSupportDirectory();
    final sep = Platform.pathSeparator;
    final dir = Directory('${support.path}${sep}plugins${sep}dsh-pet');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<Directory> _isolatedHomeDir() async {
    final base = await _basePluginDir();
    final sep = Platform.pathSeparator;
    final dir = Directory('${base.path}${sep}home');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<File> _runtimeStateFile(Directory homeDir) async {
    final sep = Platform.pathSeparator;
    return File(
      '${homeDir.path}${sep}dsh-pet${sep}standalone-runtime.json',
    );
  }

  Future<({String tag, String dirPath, String exePath})?>
      _findInstalledRuntime() async {
    final base = await _basePluginDir();
    final sep = Platform.pathSeparator;
    final metaFile = File('${base.path}${sep}installed.json');
    if (await metaFile.exists()) {
      try {
        final raw = jsonDecode(await metaFile.readAsString());
        if (raw is Map) {
          final tag = '${raw['tag'] ?? ''}'.trim();
          final dirPath = '${raw['runtime_dir'] ?? ''}'.trim();
          final exePath = '${raw['executable'] ?? ''}'.trim();
          if (tag.isNotEmpty &&
              exePath.isNotEmpty &&
              await File(exePath).exists()) {
            return (tag: tag, dirPath: dirPath, exePath: exePath);
          }
        }
      } catch (_) {}
    }
    // 兜底扫描 runtime/ 下最新版本目录
    final rtRoot = Directory('${base.path}${sep}runtime');
    if (!await rtRoot.exists()) return null;
    await for (final entity in rtRoot.list()) {
      if (entity is! Directory) continue;
      final exe = await _locateExecutable(entity.path);
      if (exe != null) {
        final tag = entity.path.split(sep).last;
        return (tag: tag, dirPath: entity.path, exePath: exe);
      }
    }
    return null;
  }

  Future<String?> _locateExecutable(String rootDir) async {
    final sep = Platform.pathSeparator;
    final candidates = Platform.isWindows
        ? <String>[
            '$rootDir${sep}dsh-pet.exe',
            '$rootDir${sep}win-unpacked${sep}dsh-pet.exe',
          ]
        : <String>[
            '$rootDir${sep}dsh-pet.sh',
            '$rootDir${sep}dsh-pet',
            '$rootDir${sep}linux-unpacked${sep}dsh-pet.sh',
            '$rootDir${sep}linux-unpacked${sep}dsh-pet',
          ];
    for (final p in candidates) {
      if (await File(p).exists()) return p;
    }
    return null;
  }

  /// 刷新当前安装与连接状态（不自动启动进程，也不自动下载）。
  Future<void> refreshStatus([AppSettings? settings]) async {
    if (!_supported) return;
    if (_installing) return;
    final homeDir = await _isolatedHomeDir();
    final installed = await _findInstalledRuntime();
    final customUrl = (settings?.dshPetCustomEndpoint ?? '').trim();

    if (_connection != null) {
      final probe = DshPetClient(connection: _connection!);
      try {
        final h = await probe.health();
        if (h != null && h.ok) {
          _emit(
            _state.copyWith(
              supported: true,
              phase: DshPetRuntimePhase.running,
              statusLabel: _connection!.managed
                  ? '运行中（端口 ${h.port ?? _state.port ?? '?'}）'
                  : '已连接外部桌宠',
              installedVersion: installed?.tag ?? _state.installedVersion,
              runtimeDir: installed?.dirPath ?? _state.runtimeDir,
              homeDir: homeDir.path,
              port: h.port ?? _state.port,
              pid: h.pid ?? _connection!.pid,
              externalMode: !_connection!.managed,
              clearError: true,
            ),
          );
          return;
        }
      } finally {
        probe.close();
      }
    }

    if (customUrl.isNotEmpty) {
      _emit(
        _state.copyWith(
          supported: true,
          phase: DshPetRuntimePhase.installedStopped,
          statusLabel: '外部桌宠模式（未连接）',
          installedVersion: installed?.tag ?? '',
          runtimeDir: installed?.dirPath ?? '',
          homeDir: homeDir.path,
          externalMode: true,
          clearPort: true,
          clearPid: true,
        ),
      );
      return;
    }

    if (installed == null) {
      _emit(
        _state.copyWith(
          supported: true,
          phase: DshPetRuntimePhase.notInstalled,
          statusLabel: '未安装桌宠运行包',
          installedVersion: '',
          runtimeDir: '',
          homeDir: homeDir.path,
          externalMode: false,
          clearPort: true,
          clearPid: true,
        ),
      );
    } else {
      _emit(
        _state.copyWith(
          supported: true,
          phase: DshPetRuntimePhase.installedStopped,
          statusLabel: '已安装（${installed.tag}，未运行）',
          installedVersion: installed.tag,
          runtimeDir: installed.dirPath,
          homeDir: homeDir.path,
          externalMode: false,
          clearPort: true,
          clearPid: true,
        ),
      );
    }
  }

  void cancelDownload() {
    _cancelRequested = true;
  }

  /// 一键下载、SHA-256 校验并解压托管桌宠补丁绿色包。
  Future<bool> installRuntime({
    AppSettings? settings,
    String? releaseTag,
  }) async {
    if (!_supported) return false;
    if (_installing) return false;
    _installing = true;
    _cancelRequested = false;

    final tag = (releaseTag ?? defaultReleaseTag).trim();
    final asset = platformAssetName;
    final base = await _basePluginDir();
    final homeDir = await _isolatedHomeDir();
    final sep = Platform.pathSeparator;
    final tmpArchive = File('${base.path}$sep$asset.download');
    final stagingDir = Directory('${base.path}${sep}staging_$tag');
    final targetDir = Directory('${base.path}${sep}runtime$sep$tag');

    try {
      await stop();
      _emit(
        _state.copyWith(
          supported: true,
          phase: DshPetRuntimePhase.downloading,
          statusLabel: '正在准备下载桌宠运行包（$tag）…',
          targetReleaseTag: tag,
          homeDir: homeDir.path,
          downloadProgress: 0,
          clearError: true,
        ),
      );

      final candidates = _buildDownloadCandidates(
        settings: settings,
        tag: tag,
        asset: asset,
      );
      String? expectedSha256;
      String? lastErr;
      var downloaded = false;

      for (final candidate in candidates) {
        if (_cancelRequested) {
          throw StateError('已取消下载');
        }
        try {
          if (candidate.sumsUrl != null && expectedSha256 == null) {
            expectedSha256 = await _fetchExpectedSha256(
              candidate.sumsUrl!,
              asset,
              headers: candidate.headers,
            );
          }
          final headerSha = await _streamDownload(
            uri: candidate.uri,
            headers: candidate.headers,
            destination: tmpArchive,
            label: candidate.label,
          );
          if ((headerSha ?? '').isNotEmpty) {
            expectedSha256 = headerSha!.toLowerCase();
          }
          downloaded = true;
          break;
        } catch (e) {
          if (_cancelRequested) rethrow;
          lastErr = '${candidate.label}：$e';
          debugPrint('[DshPetRuntime] candidate failed ($lastErr)');
        }
      }

      if (!downloaded) {
        throw StateError(lastErr ?? '所有下载源均不可用，请确认发布包 $tag 已发布');
      }

      if (expectedSha256 != null && expectedSha256.isNotEmpty) {
        _emit(
          _state.copyWith(
            phase: DshPetRuntimePhase.extracting,
            statusLabel: '正在校验安装包完整性（SHA-256）…',
            clearProgress: true,
          ),
        );
        final actualSha = await _computeFileSha256(tmpArchive.path);
        if (actualSha != null && actualSha.toLowerCase() != expectedSha256) {
          throw StateError('安装包 SHA-256 校验失败，请重新下载');
        }
      }

      _emit(
        _state.copyWith(
          phase: DshPetRuntimePhase.extracting,
          statusLabel: '正在解压桌宠运行包…',
          clearProgress: true,
        ),
      );

      if (await stagingDir.exists()) {
        await stagingDir.delete(recursive: true);
      }
      await stagingDir.create(recursive: true);
      await _extractArchive(tmpArchive.path, stagingDir.path);

      if (await targetDir.exists()) {
        await targetDir.delete(recursive: true);
      }
      await targetDir.parent.create(recursive: true);
      await stagingDir.rename(targetDir.path);

      final exePath = await _locateExecutable(targetDir.path);
      if (exePath == null) {
        throw StateError('解压后未找到桌宠可执行程序');
      }
      if (Platform.isLinux) {
        await _runQuiet('chmod', ['+x', exePath]);
        final rawBin = '${File(exePath).parent.path}${sep}dsh-pet';
        if (await File(rawBin).exists()) {
          await _runQuiet('chmod', ['+x', rawBin]);
        }
      }

      final metaFile = File('${base.path}${sep}installed.json');
      await metaFile.writeAsString(
        const JsonEncoder.withIndent('  ').convert({
          'tag': tag,
          'installed_at': DateTime.now().toUtc().toIso8601String(),
          'runtime_dir': targetDir.path,
          'executable': exePath,
        }),
        flush: true,
      );

      _emit(
        _state.copyWith(
          phase: DshPetRuntimePhase.installedStopped,
          statusLabel: '安装完成（$tag）',
          installedVersion: tag,
          runtimeDir: targetDir.path,
          homeDir: homeDir.path,
          clearProgress: true,
          clearError: true,
        ),
      );
      return true;
    } catch (e) {
      final cancelled = _cancelRequested;
      _emit(
        _state.copyWith(
          phase: _state.isInstalled
              ? DshPetRuntimePhase.installedStopped
              : (cancelled
                  ? DshPetRuntimePhase.notInstalled
                  : DshPetRuntimePhase.error),
          statusLabel: cancelled ? '已取消下载' : '桌宠安装失败',
          lastError: cancelled ? null : '$e',
          clearProgress: true,
          clearError: cancelled,
        ),
      );
      return false;
    } finally {
      _installing = false;
      try {
        if (await tmpArchive.exists()) await tmpArchive.delete();
      } catch (_) {}
      try {
        if (await stagingDir.exists()) await stagingDir.delete(recursive: true);
      } catch (_) {}
    }
  }

  List<({String label, Uri uri, Map<String, String> headers, String? sumsUrl})>
      _buildDownloadCandidates({
    required AppSettings? settings,
    required String tag,
    required String asset,
  }) {
    final list = <({
      String label,
      Uri uri,
      Map<String, String> headers,
      String? sumsUrl,
    })>[];
    final base = (settings?.baseUrl ?? '').trim().replaceAll(RegExp(r'/+$'), '');
    final key = (settings?.apiKey ?? '').trim();
    if (base.isNotEmpty && key.isNotEmpty && !(settings?.demoMode ?? false)) {
      final serverUri = Uri.tryParse(
        '$base/api/v1/releases/download?version=${Uri.encodeQueryComponent(tag)}&component=pet&os=$_platformOs&arch=amd64',
      );
      if (serverUri != null) {
        list.add((
          label: '私有服务端镜像',
          uri: serverUri,
          headers: {
            'Authorization': 'Bearer $key',
            'User-Agent': 'qingya-desktop',
          },
          sumsUrl: null,
        ));
      }
    }
    final ghUrl =
        'https://github.com/$defaultReleaseRepo/releases/download/$tag/$asset';
    final sumsUrl =
        'https://github.com/$defaultReleaseRepo/releases/download/$tag/sha256sums.txt';
    list.add((
      label: 'GitHub 发布源',
      uri: Uri.parse(ghUrl),
      headers: const {'User-Agent': 'qingya-desktop'},
      sumsUrl: sumsUrl,
    ));
    return list;
  }

  Future<String?> _fetchExpectedSha256(
    String sumsUrl,
    String assetName, {
    required Map<String, String> headers,
  }) async {
    final client = http.Client();
    try {
      final resp = await client
          .get(Uri.parse(sumsUrl), headers: headers)
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) return null;
      return parseSha256Sums(resp.body)[assetName];
    } catch (_) {
      return null;
    } finally {
      client.close();
    }
  }

  Future<String?> _streamDownload({
    required Uri uri,
    required Map<String, String> headers,
    required File destination,
    required String label,
  }) async {
    final client = http.Client();
    IOSink? sink;
    try {
      final req = http.Request('GET', uri)..headers.addAll(headers);
      final resp = await client.send(req).timeout(const Duration(seconds: 30));
      if (resp.statusCode != 200) {
        throw StateError('HTTP ${resp.statusCode}');
      }
      final total = resp.contentLength ?? 0;
      if (await destination.exists()) {
        await destination.delete();
      }
      sink = destination.openWrite();
      var received = 0;
      var lastReport = DateTime.fromMillisecondsSinceEpoch(0);
      await for (final chunk in resp.stream) {
        if (_cancelRequested) {
          throw StateError('已取消下载');
        }
        sink.add(chunk);
        received += chunk.length;
        final now = DateTime.now();
        if (now.difference(lastReport).inMilliseconds >= 120) {
          lastReport = now;
          final pct = total > 0 ? (received / total).clamp(0.0, 1.0) : null;
          final mb = (received / (1024 * 1024)).toStringAsFixed(1);
          final totalMb = total > 0
              ? '/${(total / (1024 * 1024)).toStringAsFixed(0)} MB'
              : ' MB';
          _emit(
            _state.copyWith(
              phase: DshPetRuntimePhase.downloading,
              statusLabel: '正在从$label下载（$mb$totalMb）',
              downloadProgress: pct,
            ),
          );
        }
      }
      await sink.flush();
      await sink.close();
      sink = null;
      return resp.headers['x-content-sha256'];
    } finally {
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {}
      }
      client.close();
    }
  }

  Future<String?> _computeFileSha256(String path) async {
    try {
      if (Platform.isWindows) {
        final escaped = path.replaceAll("'", "''");
        final res = await Process.run('powershell', [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          "(Get-FileHash -Algorithm SHA256 -LiteralPath '$escaped').Hash",
        ]).timeout(const Duration(seconds: 45));
        if (res.exitCode == 0) {
          final hash = '${res.stdout}'.trim().toLowerCase();
          if (RegExp(r'^[0-9a-f]{64}$').hasMatch(hash)) return hash;
        }
      } else {
        final res = await Process.run('sha256sum', [path])
            .timeout(const Duration(seconds: 45));
        if (res.exitCode == 0) {
          final first = '${res.stdout}'.trim().split(RegExp(r'\s+')).first;
          if (RegExp(r'^[0-9a-f]{64}$').hasMatch(first.toLowerCase())) {
            return first.toLowerCase();
          }
        }
      }
    } catch (_) {}
    return null;
  }

  Future<void> _extractArchive(String archivePath, String destDir) async {
    if (Platform.isWindows) {
      // Windows 10/11 内置 tar.exe 解压 zip 速度远快于 PowerShell Expand-Archive。
      final tarRes = await Process.run(
        'tar',
        ['-xf', archivePath, '-C', destDir],
      ).timeout(const Duration(seconds: 90));
      if (tarRes.exitCode == 0) return;

      final src = archivePath.replaceAll("'", "''");
      final dst = destDir.replaceAll("'", "''");
      final psRes = await Process.run('powershell', [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        "Expand-Archive -LiteralPath '$src' -DestinationPath '$dst' -Force",
      ]).timeout(const Duration(seconds: 120));
      if (psRes.exitCode != 0) {
        throw StateError('解压失败：${psRes.stderr}');
      }
      return;
    }
    final res = await Process.run(
      'tar',
      ['-xzf', archivePath, '-C', destDir],
    ).timeout(const Duration(seconds: 90));
    if (res.exitCode != 0) {
      throw StateError('解压失败：${res.stderr}');
    }
  }

  /// 确保桌宠已运行并建立鉴权连接（外部自定义地址优先；否则拉起托管绿色包）。
  Future<DshPetConnection?> ensureStarted(AppSettings settings) async {
    if (!_supported) return null;
    _lastSettings = settings;
    _stopping = false;
    _restartTimer?.cancel();

    final customEndpoint = settings.dshPetCustomEndpoint.trim();
    if (customEndpoint.isNotEmpty) {
      return _connectExternal(customEndpoint);
    }

    // 若已有健康连接，直接复用。
    if (_connection != null && _connection!.managed) {
      final probe = DshPetClient(connection: _connection!);
      try {
        final h = await probe.health();
        if (h != null && h.ok) return _connection;
      } finally {
        probe.close();
      }
    }

    final installed = await _findInstalledRuntime();
    final homeDir = await _isolatedHomeDir();
    if (installed == null) {
      _connection = null;
      _emit(
        _state.copyWith(
          supported: true,
          phase: DshPetRuntimePhase.notInstalled,
          statusLabel: '请先一键下载桌宠运行包',
          installedVersion: '',
          runtimeDir: '',
          homeDir: homeDir.path,
          externalMode: false,
          clearPort: true,
          clearPid: true,
        ),
      );
      return null;
    }

    _emit(
      _state.copyWith(
        supported: true,
        phase: DshPetRuntimePhase.starting,
        statusLabel: '正在启动桌宠…',
        installedVersion: installed.tag,
        runtimeDir: installed.dirPath,
        homeDir: homeDir.path,
        externalMode: false,
        clearError: true,
      ),
    );

    final stateFile = await _runtimeStateFile(homeDir);
    // 先检查是否已有同一隔离目录的存活实例可复用。
    final existing = await _tryReuseRuntimeFile(stateFile, installed.tag);
    if (existing != null) {
      _connection = existing;
      _consecutiveFailures = 0;
      _startHealthLoop();
      return existing;
    }

    // 清理过期运行态文件后再拉起新进程。
    try {
      if (await stateFile.exists()) await stateFile.delete();
    } catch (_) {}

    try {
      final env = <String, String>{
        ...Platform.environment,
        'DSH_HOME': homeDir.path,
      };
      final workingDir = File(installed.exePath).parent.path;
      final proc = await Process.start(
        installed.exePath,
        const [],
        workingDirectory: workingDir,
        environment: env,
        mode: ProcessStartMode.detachedWithStdio,
      );
      _proc = proc;
      // 及时排空输出避免管道堵塞（日志本身由桌宠落盘到 logs.txt）。
      proc.stdout.drain<void>().catchError((_) {});
      proc.stderr.drain<void>().catchError((_) {});

      final conn = await _waitForRuntimeReady(
        stateFile: stateFile,
        version: installed.tag,
        timeout: const Duration(seconds: 15),
      );
      if (conn == null) {
        throw StateError(
          '桌宠启动超时，未检测到 standalone-runtime.json（请确认使用补丁版绿色包）',
        );
      }

      _connection = conn;
      _consecutiveFailures = 0;
      _emit(
        _state.copyWith(
          phase: DshPetRuntimePhase.running,
          statusLabel: '运行中（端口 ${Uri.parse(conn.baseUrl).port}）',
          port: Uri.parse(conn.baseUrl).port,
          pid: conn.pid,
          clearError: true,
        ),
      );
      _startHealthLoop();
      return conn;
    } catch (e) {
      _connection = null;
      _emit(
        _state.copyWith(
          phase: DshPetRuntimePhase.error,
          statusLabel: '桌宠启动失败',
          lastError: '$e',
          clearPort: true,
          clearPid: true,
        ),
      );
      return null;
    }
  }

  Future<DshPetConnection?> _connectExternal(String rawEndpoint) async {
    final normalized = rawEndpoint.trim().replaceAll(RegExp(r'/+$'), '');
    final uri = Uri.tryParse(normalized);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      _emit(
        _state.copyWith(
          phase: DshPetRuntimePhase.error,
          statusLabel: '外部桌宠地址无效',
          lastError: '请填写完整的 http://127.0.0.1:<端口> 地址',
          externalMode: true,
        ),
      );
      return null;
    }
    // 若用户指向本机 CLI 独立版，尝试自动读取默认 ~/.dsh/dsh-pet/standalone-runtime.json 中的令牌。
    var token = '';
    final defaultDshHome = _defaultUserDshHome();
    if (defaultDshHome.isNotEmpty) {
      final f = await _runtimeStateFile(Directory(defaultDshHome));
      if (await f.exists()) {
        final parsed = parseStandaloneRuntimeJson(await f.readAsString());
        if (parsed != null && parsed.port == uri.port) {
          token = parsed.token;
        }
      }
    }
    final conn = DshPetConnection(
      baseUrl: normalized,
      token: token,
      managed: false,
    );
    final client = DshPetClient(connection: conn);
    try {
      final h = await client.health();
      if (h == null || !h.ok) {
        _connection = null;
        _emit(
          _state.copyWith(
            phase: DshPetRuntimePhase.error,
            statusLabel: '无法连接外部桌宠',
            lastError: '探测 $normalized 失败，请确认桌宠已启动',
            externalMode: true,
            clearPort: true,
            clearPid: true,
          ),
        );
        return null;
      }
      final ready = DshPetConnection(
        baseUrl: normalized,
        token: token,
        pid: h.pid,
        version: h.version,
        managed: false,
      );
      _connection = ready;
      _emit(
        _state.copyWith(
          phase: DshPetRuntimePhase.running,
          statusLabel: '已连接外部桌宠（端口 ${uri.port}）',
          port: uri.port,
          pid: h.pid,
          externalMode: true,
          clearError: true,
        ),
      );
      _startHealthLoop();
      return ready;
    } finally {
      client.close();
    }
  }

  String _defaultUserDshHome() {
    final envHome = (Platform.environment['DSH_HOME'] ?? '').trim();
    if (envHome.isNotEmpty) return envHome;
    final userHome = (Platform.environment['USERPROFILE'] ??
            Platform.environment['HOME'] ??
            '')
        .trim();
    if (userHome.isEmpty) return '';
    return '$userHome${Platform.pathSeparator}.dsh';
  }

  Future<DshPetConnection?> _tryReuseRuntimeFile(
    File stateFile,
    String version,
  ) async {
    if (!await stateFile.exists()) return null;
    try {
      final parsed = parseStandaloneRuntimeJson(await stateFile.readAsString());
      if (parsed == null) return null;
      final conn = DshPetConnection(
        baseUrl: 'http://127.0.0.1:${parsed.port}',
        token: parsed.token,
        pid: parsed.pid,
        version: version,
        managed: true,
      );
      final client = DshPetClient(connection: conn);
      try {
        final h = await client.health();
        if (h != null && h.ok) {
          _emit(
            _state.copyWith(
              phase: DshPetRuntimePhase.running,
              statusLabel: '运行中（端口 ${parsed.port}）',
              port: parsed.port,
              pid: parsed.pid,
              clearError: true,
            ),
          );
          return conn;
        }
      } finally {
        client.close();
      }
    } catch (_) {}
    return null;
  }

  Future<DshPetConnection?> _waitForRuntimeReady({
    required File stateFile,
    required String version,
    required Duration timeout,
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline) && !_stopping) {
      if (await stateFile.exists()) {
        try {
          final parsed =
              parseStandaloneRuntimeJson(await stateFile.readAsString());
          if (parsed != null) {
            final conn = DshPetConnection(
              baseUrl: 'http://127.0.0.1:${parsed.port}',
              token: parsed.token,
              pid: parsed.pid,
              version: version,
              managed: true,
            );
            final client = DshPetClient(connection: conn);
            try {
              final h = await client.health();
              if (h != null && h.ok) return conn;
            } finally {
              client.close();
            }
          }
        } catch (_) {}
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    return null;
  }

  void _startHealthLoop() {
    _healthTimer?.cancel();
    _healthTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      unawaited(_checkHealth());
    });
  }

  Future<void> _checkHealth() async {
    if (_stopping || _connection == null) return;
    final conn = _connection!;
    final client = DshPetClient(connection: conn);
    bool alive = false;
    try {
      final h = await client.health();
      alive = h != null && h.ok;
    } finally {
      client.close();
    }
    if (alive || _stopping) return;

    _connection = null;
    _healthTimer?.cancel();
    if (!conn.managed) {
      _emit(
        _state.copyWith(
          phase: DshPetRuntimePhase.error,
          statusLabel: '外部桌宠连接已断开',
          lastError: '桌宠服务失去响应，请检查外部实例是否仍在运行',
          clearPort: true,
          clearPid: true,
        ),
      );
      return;
    }

    _consecutiveFailures++;
    if (_consecutiveFailures > maxConsecutiveRestarts) {
      _emit(
        _state.copyWith(
          phase: DshPetRuntimePhase.error,
          statusLabel: '桌宠异常退出，已暂停自动拉起',
          lastError: '连续异常退出超过 $maxConsecutiveRestarts 次，可在设置页手动重启',
          clearPort: true,
          clearPid: true,
        ),
      );
      return;
    }

    final delaySec = 2 * (1 << (_consecutiveFailures - 1));
    _emit(
      _state.copyWith(
        phase: DshPetRuntimePhase.starting,
        statusLabel: '桌宠已退出，$delaySec 秒后尝试重启…',
        clearPort: true,
        clearPid: true,
      ),
    );
    _restartTimer?.cancel();
    _restartTimer = Timer(Duration(seconds: delaySec), () {
      final s = _lastSettings;
      if (!_stopping && s != null && s.dshPetEnabled) {
        unawaited(ensureStarted(s));
      }
    });
  }

  Future<DshPetConnection?> restart(AppSettings settings) async {
    _consecutiveFailures = 0;
    await stop();
    return ensureStarted(settings);
  }

  /// 优雅停机托管桌宠（总耗时上限约 3 秒，绝不阻塞轻芽退出）。
  Future<void> stop() async {
    _stopping = true;
    _healthTimer?.cancel();
    _healthTimer = null;
    _restartTimer?.cancel();
    _restartTimer = null;

    final conn = _connection;
    _connection = null;
    final proc = _proc;
    _proc = null;

    if (conn != null && conn.managed) {
      final client = DshPetClient(
        connection: conn,
        timeout: const Duration(seconds: 2),
      );
      try {
        await client.shutdown();
      } finally {
        client.close();
      }
      await Future<void>.delayed(const Duration(milliseconds: 600));
      final pid = conn.pid ?? proc?.pid;
      if (pid != null && pid > 0) {
        await _killPidFallback(pid);
      }
    }

    if (_supported && !_installing) {
      await refreshStatus(_lastSettings);
    }
  }

  Future<void> _killPidFallback(int pid) async {
    if (Platform.isWindows) {
      await _runQuiet('taskkill', ['/PID', '$pid', '/T', '/F']);
    } else if (Platform.isLinux) {
      await _runQuiet('kill', ['-TERM', '$pid']);
    }
  }

  /// 清理已下载的运行包缓存（保留用户自定义配置目录）。
  Future<void> uninstallRuntime() async {
    if (!_supported) return;
    await stop();
    try {
      final base = await _basePluginDir();
      final sep = Platform.pathSeparator;
      final rtDir = Directory('${base.path}${sep}runtime');
      if (await rtDir.exists()) {
        await rtDir.delete(recursive: true);
      }
      final metaFile = File('${base.path}${sep}installed.json');
      if (await metaFile.exists()) {
        await metaFile.delete();
      }
    } catch (e) {
      debugPrint('[DshPetRuntime] uninstall cleanup warning: $e');
    }
    await refreshStatus(_lastSettings);
  }

  Future<void> _runQuiet(String exe, List<String> args) async {
    try {
      await Process.run(exe, args).timeout(const Duration(seconds: 3));
    } catch (_) {}
  }
}
