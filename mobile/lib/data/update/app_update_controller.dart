import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../desktop/desktop_platform.dart';
import '../desktop/tray_controller.dart';
import 'app_update_service.dart';

/// 应用更新全局生命周期阶段。
enum AppUpdatePhase {
  idle,
  checking,
  available,
  probing,
  downloading,
  ready,
  installing,
  upToDate,
  error,
}

/// 单次检查更新结果与本地缓存命中信息。
class AppUpdateCheckOutcome {
  const AppUpdateCheckOutcome({
    required this.result,
    this.cachedInstallerPath,
  });

  final AppUpdateCheckResult result;
  final String? cachedInstallerPath;
}

/// 全局应用更新状态（挂载于顶层 Riverpod，离开设置页后下载进度与就绪态完整保留）。
class AppUpdateState {
  const AppUpdateState({
    this.phase = AppUpdatePhase.idle,
    this.checkResult,
    this.tag = '',
    this.hint,
    this.activeSourceLabel,
    this.receivedBytes = 0,
    this.totalBytes,
    this.bytesPerSecond,
    this.readyInstallerPath,
    this.errorMessage,
    this.bannerDismissed = false,
    this.backgroundOnly = false,
    this.ignoredTag = '',
  });

  final AppUpdatePhase phase;
  final AppUpdateCheckResult? checkResult;
  final String tag;
  final String? hint;
  final String? activeSourceLabel;
  final int receivedBytes;
  final int? totalBytes;
  final double? bytesPerSecond;
  final String? readyInstallerPath;
  final String? errorMessage;
  final bool bannerDismissed;
  final bool backgroundOnly;
  final String ignoredTag;

  bool get isChecking => phase == AppUpdatePhase.checking;
  bool get isProbing => phase == AppUpdatePhase.probing;
  bool get isDownloading =>
      phase == AppUpdatePhase.probing || phase == AppUpdatePhase.downloading;
  bool get isInstalling => phase == AppUpdatePhase.installing;
  bool get isReady =>
      readyInstallerPath != null &&
      readyInstallerPath!.isNotEmpty &&
      !isDownloading;

  double? get progress {
    if (phase == AppUpdatePhase.probing) return null;
    if (totalBytes != null && totalBytes! > 0) {
      return (receivedBytes / totalBytes!).clamp(0.0, 1.0);
    }
    return null;
  }

  int? get progressPercent {
    final p = progress;
    if (p == null) return null;
    return (p * 100).round().clamp(0, 100);
  }

  String get formattedSpeed {
    final bps = bytesPerSecond;
    if (bps == null || bps <= 0) return '';
    if (bps >= 1024 * 1024) {
      return '${(bps / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    }
    if (bps >= 1024) {
      return '${(bps / 1024).round()} KB/s';
    }
    return '${bps.round()} B/s';
  }

  String get formattedTransferred {
    final mb = (receivedBytes / 1024 / 1024).toStringAsFixed(1);
    if (totalBytes != null && totalBytes! > 0) {
      final tmb = (totalBytes! / 1024 / 1024).toStringAsFixed(1);
      return '$mb / $tmb MB';
    }
    return '$mb MB';
  }

  /// 供设置页单行右侧展示的简洁状态文本。
  String get settingsValueLabel {
    if (isProbing) return '测速优选下载源…';
    if (phase == AppUpdatePhase.downloading) {
      final pct = progressPercent;
      final spd = formattedSpeed;
      if (pct != null && spd.isNotEmpty) return '$pct% · $spd';
      if (pct != null) return '下载中 $pct%';
      if (spd.isNotEmpty) return '下载中 · $spd';
      return hint ?? '下载中…';
    }
    if (isChecking) return '检查中…';
    if (isInstalling) return hint ?? '正在打开安装…';
    return hint ?? '检查新版本';
  }

  /// 供设置页下载卡片和悬浮提示条展示的明细行（含优选源、进度和实时速度）。
  String get downloadDetailLabel {
    if (isProbing) {
      final count = checkResult?.effectiveSources.length ?? 0;
      return count > 1 ? '正在并发测速 $count 个下载源…' : '正在连接下载源…';
    }
    final parts = <String>[];
    if ((activeSourceLabel ?? '').isNotEmpty) {
      parts.add(activeSourceLabel!);
    }
    if (receivedBytes > 0 || (totalBytes != null && totalBytes! > 0)) {
      parts.add(formattedTransferred);
    }
    final spd = formattedSpeed;
    if (spd.isNotEmpty) {
      parts.add(spd);
    }
    return parts.isEmpty ? '正在下载安装包…' : parts.join(' · ');
  }

  /// 是否应在非设置页展示右下角全局更新提示条（发现新版本、下载中、就绪或非静默失败）。
  bool get shouldShowFloatingBanner {
    if (bannerDismissed) return false;
    if (isDownloading) return true;
    if (isReady) return true;
    if (phase == AppUpdatePhase.available &&
        tag.isNotEmpty &&
        tag != ignoredTag) {
      return true;
    }
    if (phase == AppUpdatePhase.error &&
        checkResult != null &&
        !backgroundOnly) {
      return true;
    }
    return false;
  }

  static const _unset = Object();

  AppUpdateState copyWith({
    AppUpdatePhase? phase,
    Object? checkResult = _unset,
    String? tag,
    Object? hint = _unset,
    Object? activeSourceLabel = _unset,
    int? receivedBytes,
    Object? totalBytes = _unset,
    Object? bytesPerSecond = _unset,
    Object? readyInstallerPath = _unset,
    Object? errorMessage = _unset,
    bool? bannerDismissed,
    bool? backgroundOnly,
    String? ignoredTag,
  }) {
    return AppUpdateState(
      phase: phase ?? this.phase,
      checkResult: identical(checkResult, _unset)
          ? this.checkResult
          : checkResult as AppUpdateCheckResult?,
      tag: tag ?? this.tag,
      hint: identical(hint, _unset) ? this.hint : hint as String?,
      activeSourceLabel: identical(activeSourceLabel, _unset)
          ? this.activeSourceLabel
          : activeSourceLabel as String?,
      receivedBytes: receivedBytes ?? this.receivedBytes,
      totalBytes: identical(totalBytes, _unset)
          ? this.totalBytes
          : totalBytes as int?,
      bytesPerSecond: identical(bytesPerSecond, _unset)
          ? this.bytesPerSecond
          : bytesPerSecond as double?,
      readyInstallerPath: identical(readyInstallerPath, _unset)
          ? this.readyInstallerPath
          : readyInstallerPath as String?,
      errorMessage: identical(errorMessage, _unset)
          ? this.errorMessage
          : errorMessage as String?,
      bannerDismissed: bannerDismissed ?? this.bannerDismissed,
      backgroundOnly: backgroundOnly ?? this.backgroundOnly,
      ignoredTag: ignoredTag ?? this.ignoredTag,
    );
  }
}

/// 全局应用更新控制器：统一管理版本检查、多源竞速后台下载与安装调起。
class AppUpdateController extends StateNotifier<AppUpdateState> {
  AppUpdateController({
    AppUpdateService? service,
    bool Function()? isDesktop,
    Future<void> Function()? onDesktopQuit,
    Duration desktopQuitDelay = const Duration(milliseconds: 450),
  })  : _service = service ?? AppUpdateService(),
        _isDesktop = isDesktop ?? _defaultIsDesktop,
        _onDesktopQuit = onDesktopQuit ?? _defaultDesktopQuit,
        _desktopQuitDelay = desktopQuitDelay,
        super(const AppUpdateState());

  static bool _defaultIsDesktop() => isQingyaDesktop;
  static Future<void> _defaultDesktopQuit() => TrayController.instance.quit();

  final AppUpdateService _service;
  final bool Function() _isDesktop;
  final Future<void> Function() _onDesktopQuit;
  final Duration _desktopQuitDelay;

  int _downloadSeq = 0;
  int _cancelledSeq = -1;
  bool _settingsPageVisible = false;
  bool _leftSettingsDuringDownload = false;
  Timer? _initialAutoCheckTimer;
  Timer? _periodicAutoCheckTimer;
  bool _autoCheckEnabled = false;

  @override
  void dispose() {
    stopAutoCheck();
    super.dispose();
  }

  /// 同步用户已忽略的版本标签，避免对同一版本重复弹出右下角提示。
  void syncIgnoredTag(String tag) {
    final clean = tag.trim();
    if (!mounted || state.ignoredTag == clean) return;
    state = state.copyWith(ignoredTag: clean);
  }

  /// 配置启动延迟检查与后台定时检查（默认开启时启动 12s 检查一次，之后每 6 小时检查一次）。
  void configureAutoCheck({
    required bool enabled,
    required Future<
            ({
              String currentVersion,
              String? serverBaseUrl,
              String? apiKey,
            })?> Function()
        contextLoader,
    Duration initialDelay = const Duration(seconds: 12),
    Duration interval = const Duration(hours: 6),
  }) {
    if (!enabled) {
      stopAutoCheck();
      return;
    }
    if (_autoCheckEnabled && _periodicAutoCheckTimer != null) {
      return;
    }
    stopAutoCheck();
    _autoCheckEnabled = true;

    Future<void> runSilent() async {
      if (!mounted || !_autoCheckEnabled) return;
      final ctx = await contextLoader();
      if (!mounted || ctx == null || ctx.currentVersion.trim().isEmpty) return;
      await checkForUpdate(
        currentVersion: ctx.currentVersion,
        serverBaseUrl: ctx.serverBaseUrl,
        apiKey: ctx.apiKey,
        silent: true,
      );
    }

    _initialAutoCheckTimer = Timer(initialDelay, () => unawaited(runSilent()));
    _periodicAutoCheckTimer = Timer.periodic(
      interval,
      (_) => unawaited(runSilent()),
    );
  }

  /// 停止所有自动检查更新定时器。
  void stopAutoCheck() {
    _autoCheckEnabled = false;
    _initialAutoCheckTimer?.cancel();
    _initialAutoCheckTimer = null;
    _periodicAutoCheckTimer?.cancel();
    _periodicAutoCheckTimer = null;
  }

  /// 记录用户当前是否停留在设置页，用于在后台下载完成时决定静默提示还是直接拉起安装。
  /// 不写入 Riverpod 状态，避免页面 dispose 期间触发多余重绘。
  void setSettingsPageVisible(bool visible) {
    if (!visible && state.isDownloading) {
      _leftSettingsDuringDownload = true;
    }
    _settingsPageVisible = visible;
  }

  /// 检查最新版本并探测本地是否已有同版本完整缓存包；[silent] 为 true 时后台静默执行不打扰界面。
  Future<AppUpdateCheckOutcome?> checkForUpdate({
    required String currentVersion,
    String? serverBaseUrl,
    String? apiKey,
    bool silent = false,
  }) async {
    if (state.isChecking || state.isDownloading || state.isInstalling) {
      return null;
    }
    if (!silent) {
      state = state.copyWith(
        phase: AppUpdatePhase.checking,
        hint: '正在检查…',
        errorMessage: null,
        backgroundOnly: false,
      );
    }
    try {
      final result = await _service.checkLatest(
        currentVersion,
        serverBaseUrl: serverBaseUrl,
        apiKey: apiKey,
      );
      if (!mounted) return null;
      if (!result.ok) {
        if (silent) return null;
        final msg = result.message ?? '检查失败';
        state = state.copyWith(
          phase: AppUpdatePhase.error,
          hint: msg,
          errorMessage: msg,
          backgroundOnly: false,
        );
        return AppUpdateCheckOutcome(result: result);
      }
      if (!result.hasUpdate) {
        if (!silent) {
          state = state.copyWith(
            phase: AppUpdatePhase.upToDate,
            checkResult: result,
            tag: result.tag,
            hint: '已是最新（${result.tag}）',
            readyInstallerPath: null,
            errorMessage: null,
            bannerDismissed: true,
            backgroundOnly: false,
          );
        }
        return AppUpdateCheckOutcome(result: result);
      }
      final ignored = silent && result.tag == state.ignoredTag;
      if (!result.hasDownloadSource) {
        state = state.copyWith(
          phase: AppUpdatePhase.available,
          checkResult: result,
          tag: result.tag,
          hint: '发现 ${result.tag}，但未找到安装包',
          errorMessage: null,
          bannerDismissed: ignored,
          backgroundOnly: silent,
        );
        return AppUpdateCheckOutcome(result: result);
      }

      final cachedPath = await _service.findCachedInstaller(
        tag: result.tag,
        expectedSize: result.assetSize,
        expectedSha256: result.expectedSha256,
      );
      if (!mounted) return null;
      state = state.copyWith(
        phase: cachedPath != null
            ? AppUpdatePhase.ready
            : AppUpdatePhase.available,
        checkResult: result,
        tag: result.tag,
        totalBytes: result.assetSize,
        readyInstallerPath: cachedPath,
        hint: cachedPath != null
            ? '已下载 ${result.tag}（可直接安装）'
            : '发现 ${result.tag}',
        errorMessage: null,
        bannerDismissed: ignored,
        backgroundOnly: silent,
      );
      return AppUpdateCheckOutcome(
        result: result,
        cachedInstallerPath: cachedPath,
      );
    } catch (e) {
      if (!mounted || silent) return null;
      final msg = '检查失败：$e';
      state = state.copyWith(
        phase: AppUpdatePhase.error,
        hint: msg,
        errorMessage: msg,
        backgroundOnly: false,
      );
      return AppUpdateCheckOutcome(
        result: AppUpdateCheckResult.failure(msg),
      );
    }
  }

  /// 启动更新包下载（支持多源并发测速与离开设置页后持续后台下载）。
  Future<void> startDownload(
    AppUpdateCheckResult result, {
    bool forceRedownload = false,
    bool backgroundOnly = false,
  }) async {
    if (state.isDownloading || state.isInstalling) return;
    final sources = result.effectiveSources;
    if (sources.isEmpty) return;

    final seq = ++_downloadSeq;
    _cancelledSeq = -1;
    _leftSettingsDuringDownload = backgroundOnly || !_settingsPageVisible;

    final isMultiSource = sources.length > 1;
    state = state.copyWith(
      phase: isMultiSource
          ? AppUpdatePhase.probing
          : AppUpdatePhase.downloading,
      checkResult: result,
      tag: result.tag,
      activeSourceLabel: isMultiSource ? null : sources.first.label,
      receivedBytes: 0,
      totalBytes: result.assetSize,
      bytesPerSecond: null,
      errorMessage: null,
      bannerDismissed: false,
      backgroundOnly: backgroundOnly,
      hint: isMultiSource
          ? '正在测速优选下载源…'
          : (forceRedownload ? '正在重新下载…' : '下载中…'),
    );

    unawaited(
      _service.updateDownloadNotification(
        tag: result.tag,
        title: '正在后台下载轻芽 ${result.tag}',
        detail: isMultiSource ? '正在测速优选最快下载源…' : '正在连接下载源…',
      ),
    );

    final watch = Stopwatch()..start();
    var lastUiMs = -1000;
    var lastNotifMs = -1000;
    var lastSampleMs = 0;
    var lastSampleBytes = 0;
    double? smoothedBps;

    try {
      final file = await _service.downloadApk(
        url: result.apkUrl ?? sources.first.url,
        tag: result.tag,
        sources: sources,
        expectedSize: result.assetSize,
        expectedSha256: result.expectedSha256,
        authToken: result.authToken,
        forceRedownload: forceRedownload,
        isCancelled: () => !mounted || _cancelledSeq == seq,
        onSourceSelected: (source) {
          if (!mounted || _cancelledSeq == seq) return;
          // 切源或竞速定胜负时重置测速基线，避免跨源计算速率失真。
          lastSampleMs = watch.elapsedMilliseconds;
          lastSampleBytes = 0;
          smoothedBps = null;
          lastUiMs = -1000;
          state = state.copyWith(
            phase: AppUpdatePhase.downloading,
            activeSourceLabel: source.label,
            receivedBytes: 0,
            bytesPerSecond: null,
            hint: '下载中 · ${source.label}',
          );
        },
        onProgress: (received, total) {
          if (!mounted || _cancelledSeq == seq) return;
          final nowMs = watch.elapsedMilliseconds;
          final isComplete = total != null && total > 0 && received >= total;

          // 按增量窗口平滑计算实时下载速度。
          final dtMs = nowMs - lastSampleMs;
          if (dtMs >= 350 && received >= lastSampleBytes) {
            final instantBps =
                (received - lastSampleBytes) * 1000.0 / dtMs;
            smoothedBps = smoothedBps == null
                ? instantBps
                : (smoothedBps! * 0.65 + instantBps * 0.35);
            lastSampleMs = nowMs;
            lastSampleBytes = received;
          }

          if (isComplete || nowMs - lastUiMs >= 200) {
            lastUiMs = nowMs;
            final mb = (received / 1024 / 1024).toStringAsFixed(1);
            final hint = (total != null && total > 0)
                ? '下载中 $mb / ${(total / 1024 / 1024).toStringAsFixed(1)} MB'
                : '下载中 $mb MB';
            state = state.copyWith(
              phase: AppUpdatePhase.downloading,
              receivedBytes: received,
              totalBytes: total ?? state.totalBytes,
              bytesPerSecond: smoothedBps,
              hint: hint,
            );
          }

          if (isComplete || nowMs - lastNotifMs >= 800) {
            lastNotifMs = nowMs;
            final pct = (total != null && total > 0)
                ? ((received * 100) ~/ total).clamp(0, 100)
                : null;
            final detailParts = <String>[];
            if ((state.activeSourceLabel ?? '').isNotEmpty) {
              detailParts.add(state.activeSourceLabel!);
            }
            if (pct != null) {
              detailParts.add('$pct%');
            }
            if (state.formattedSpeed.isNotEmpty) {
              detailParts.add(state.formattedSpeed);
            }
            unawaited(
              _service.updateDownloadNotification(
                tag: result.tag,
                title: '正在后台下载轻芽 ${result.tag}',
                detail: detailParts.join(' · '),
                progress: pct,
                max: pct != null ? 100 : null,
              ),
            );
          }
        },
      );

      if (!mounted || _cancelledSeq == seq) {
        unawaited(_service.cancelDownloadNotification());
        return;
      }

      final finalTotal = state.totalBytes ?? result.assetSize;
      state = state.copyWith(
        phase: AppUpdatePhase.ready,
        readyInstallerPath: file.path,
        tag: result.tag,
        receivedBytes: finalTotal ?? state.receivedBytes,
        totalBytes: finalTotal,
        bytesPerSecond: null,
        errorMessage: null,
        bannerDismissed: false,
        hint: '安装包已就绪（${result.tag}）',
      );

      final shouldAutoInstall =
          !backgroundOnly &&
          !_leftSettingsDuringDownload &&
          _settingsPageVisible;
      if (shouldAutoInstall) {
        unawaited(_service.cancelDownloadNotification());
        await installReady();
      } else {
        unawaited(
          _service.showDownloadReadyNotification(
            tag: result.tag,
            path: file.path,
          ),
        );
      }
    } catch (e) {
      unawaited(_service.cancelDownloadNotification());
      if (!mounted) return;
      final msg = '$e';
      if (_cancelledSeq == seq || msg == '已取消下载') {
        final hasCached = (state.readyInstallerPath ?? '').isNotEmpty;
        state = state.copyWith(
          phase: hasCached
              ? AppUpdatePhase.ready
              : (state.checkResult != null
                  ? AppUpdatePhase.available
                  : AppUpdatePhase.idle),
          receivedBytes: 0,
          bytesPerSecond: null,
          errorMessage: null,
          hint: '已取消下载',
          bannerDismissed: !hasCached,
        );
        return;
      }
      state = state.copyWith(
        phase: AppUpdatePhase.error,
        receivedBytes: 0,
        bytesPerSecond: null,
        errorMessage: msg,
        hint: msg,
        bannerDismissed: false,
      );
    } finally {
      watch.stop();
    }
  }

  /// 取消当前正在进行的测速或下载任务。
  void cancelDownload() {
    if (!state.isDownloading) return;
    _cancelledSeq = _downloadSeq;
    unawaited(_service.cancelDownloadNotification());
    final hasCached = (state.readyInstallerPath ?? '').isNotEmpty;
    state = state.copyWith(
      phase: hasCached
          ? AppUpdatePhase.ready
          : (state.checkResult != null
              ? AppUpdatePhase.available
              : AppUpdatePhase.idle),
      receivedBytes: 0,
      bytesPerSecond: null,
      hint: '已取消下载',
      bannerDismissed: !hasCached,
    );
  }

  /// 安装已下载就绪的安装包；失败时返回错误提示文本供页面按需展示。
  Future<String?> installReady() async {
    final path = state.readyInstallerPath;
    if (path == null || path.isEmpty || state.isInstalling) return null;

    unawaited(_service.cancelDownloadNotification());
    state = state.copyWith(
      phase: AppUpdatePhase.installing,
      hint: '正在打开安装…',
      errorMessage: null,
    );

    try {
      await _service.installApk(path);
      if (!mounted) return null;
      if (_isDesktop()) {
        state = state.copyWith(
          phase: AppUpdatePhase.installing,
          hint: '安装程序已启动，即将退出轻芽以完成安装…',
        );
        // 主动停止内置采集端并退出主程序，避免覆盖安装时文件被占用。
        unawaited(
          Future<void>.delayed(_desktopQuitDelay, () => _onDesktopQuit()),
        );
        return null;
      }
      state = state.copyWith(
        phase: AppUpdatePhase.ready,
        hint: '已调起系统安装（安装包已保留）',
      );
      return null;
    } catch (e) {
      if (!mounted) return '$e';
      final msg = '$e';
      final clearCached =
          msg.contains('安装包已损坏') || msg.contains('安装包不存在');
      state = state.copyWith(
        phase: clearCached ? AppUpdatePhase.error : AppUpdatePhase.ready,
        readyInstallerPath: clearCached ? null : path,
        hint: msg,
        errorMessage: msg == '已取消安装' ? null : msg,
      );
      return msg == '已取消安装' ? null : msg;
    }
  }

  /// 仅收起全局悬浮提示条，不取消后台下载，也不删除已缓存安装包。
  void dismissBanner() {
    if (!mounted || state.bannerDismissed) return;
    state = state.copyWith(bannerDismissed: true);
  }

  /// 忽略当前发现的版本，避免后续定时检查重复弹出右下角提醒。
  Future<void> ignoreCurrentVersion(
    Future<void> Function(String tag) persistIgnoredTag,
  ) async {
    final target = state.tag.trim();
    if (!mounted || target.isEmpty) return;
    state = state.copyWith(ignoredTag: target, bannerDismissed: true);
    await persistIgnoredTag(target);
  }
}

final appUpdateControllerProvider =
    StateNotifierProvider<AppUpdateController, AppUpdateState>(
  (ref) => AppUpdateController(),
);
