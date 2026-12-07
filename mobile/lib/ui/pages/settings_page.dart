import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/desktop/desktop_monitor.dart';
import '../../data/desktop/desktop_platform.dart';
import '../../data/desktop/pet/dsh_pet_runtime.dart';
import '../../data/desktop/presenter/local_webhook_sink.dart';
import '../../data/desktop/presenter/presentation_coordinator.dart';
import '../../data/desktop/tray_controller.dart';
import '../../data/monitor/monitor_bridge.dart';
import '../../data/prefs/package_info_provider.dart';
import '../../data/prefs/settings_store.dart';
import '../../data/repo/status_repository.dart';
import '../../data/repo/usage_repository.dart';
import '../../data/update/app_update_service.dart';
import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/prototype_widgets.dart';

enum _UpdateDialogAction { cancel, proceed, redownload }

/// 设置页：统一半透明吸顶页头，桌面端居中限宽，技术诊断信息默认折叠收纳。
class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key});

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  String _monitorStatus = MonitorBridge.lastStatus;
  DesktopMonitorState _desktopMonitor = DesktopMonitorController.instance.state;
  StreamSubscription<DesktopMonitorState>? _desktopMonitorSub;
  DshPetRuntimeState _petRuntime = DshPetRuntimeManager.instance.state;
  StreamSubscription<DshPetRuntimeState>? _petRuntimeSub;
  LocalWebhookStatus _webhookStatus = const LocalWebhookStatus();
  StreamSubscription<LocalWebhookStatus>? _webhookStatusSub;
  bool _testingPetBubble = false;
  final _updater = AppUpdateService();
  bool _checkingUpdate = false;
  bool _downloading = false;
  bool _installing = false;
  bool _cancelDownload = false;
  double? _downloadProgress;
  String? _updateHint;
  String? _cachedInstallerPath;
  String? _cachedUpdateTag;
  AppUpdateCheckResult? _cachedUpdateResult;

  Future<void> _refreshMonitorLabel() async {
    final s = ref.read(settingsProvider);
    await MonitorBridge.apply(s);
    await DesktopMonitorController.instance.apply(s);
    if (!mounted) return;
    setState(() {
      _monitorStatus = MonitorBridge.lastStatus;
      _desktopMonitor = DesktopMonitorController.instance.state;
    });
  }

  @override
  void initState() {
    super.initState();
    _desktopMonitorSub =
        DesktopMonitorController.instance.stateStream.listen((next) {
      if (!mounted) return;
      setState(() => _desktopMonitor = next);
    });
    _petRuntimeSub = DshPetRuntimeManager.instance.stateStream.listen((next) {
      if (!mounted) return;
      setState(() => _petRuntime = next);
    });
    final webhookSink =
        ref.read(desktopPresentationCoordinatorProvider.notifier).webhookSink;
    _webhookStatus = webhookSink.status;
    _webhookStatusSub = webhookSink.statusStream.listen((next) {
      if (!mounted) return;
      setState(() => _webhookStatus = next);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _refreshMonitorLabel();
      unawaited(
        DshPetRuntimeManager.instance.refreshStatus(ref.read(settingsProvider)),
      );
    });
  }

  @override
  void dispose() {
    unawaited(_desktopMonitorSub?.cancel() ?? Future.value());
    unawaited(_petRuntimeSub?.cancel() ?? Future.value());
    unawaited(_webhookStatusSub?.cancel() ?? Future.value());
    super.dispose();
  }

  Future<void> _installAndStartPet() async {
    final settings = ref.read(settingsProvider);
    final ok = await DshPetRuntimeManager.instance.installRuntime(
      settings: settings,
    );
    if (!mounted) return;
    if (ok && ref.read(settingsProvider).dshPetEnabled) {
      await ref
          .read(desktopPresentationCoordinatorProvider.notifier)
          .refreshPetConnection();
    }
  }

  Future<void> _startOrRestartPet({bool restart = false}) async {
    final settings = ref.read(settingsProvider);
    if (restart) {
      await DshPetRuntimeManager.instance.restart(settings);
    } else {
      await DshPetRuntimeManager.instance.ensureStarted(settings);
    }
    if (!mounted) return;
    await ref
        .read(desktopPresentationCoordinatorProvider.notifier)
        .refreshPetConnection();
  }

  Future<void> _testPetBubble() async {
    if (_testingPetBubble) return;
    setState(() => _testingPetBubble = true);
    try {
      final ok = await ref
          .read(desktopPresentationCoordinatorProvider.notifier)
          .sendPetTestBubble();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(ok ? '已向桌宠发送测试气泡' : '发送失败，请先启动或连接桌宠'),
        ),
      );
    } finally {
      if (mounted) setState(() => _testingPetBubble = false);
    }
  }

  Future<void> _showPetAdvancedSheet({
    required AppSettings settings,
    required Future<void> Function(AppSettings next) saveLocal,
  }) async {
    final petIdCtrl = TextEditingController(text: settings.dshPetTargetId);
    final endpointCtrl =
        TextEditingController(text: settings.dshPetCustomEndpoint);
    try {
      await showQingyaAdaptiveSheet<void>(
        context: context,
        desktopMaxWidth: 460,
        builder: (ctx) {
          final c = ctx.qingya;
          return SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 10, 20, 22),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '桌宠高级配置',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '留空外部地址时由轻芽一键托管补丁绿色包；如本机已运行桌宠服务，也可填本地地址直连。',
                  style: TextStyle(
                    fontSize: 12,
                    color: c.textTertiary,
                    height: 1.45,
                  ),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: petIdCtrl,
                  decoration: const InputDecoration(
                    labelText: '目标宠物 ID',
                    hintText: 'main',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: endpointCtrl,
                  decoration: const InputDecoration(
                    labelText: '外部桌宠地址（可选）',
                    hintText: '留空使用内置托管，例如 http://127.0.0.1:3080',
                  ),
                ),
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: () {
                    final nextPetId = petIdCtrl.text.trim().isEmpty
                        ? 'main'
                        : petIdCtrl.text.trim();
                    final nextEndpoint = endpointCtrl.text.trim();
                    Navigator.of(ctx).pop();
                    unawaited(() async {
                      await saveLocal(
                        settings.copyWith(
                          dshPetTargetId: nextPetId,
                          dshPetCustomEndpoint: nextEndpoint,
                        ),
                      );
                      await DshPetRuntimeManager.instance.refreshStatus(
                        ref.read(settingsProvider),
                      );
                      await ref
                          .read(desktopPresentationCoordinatorProvider.notifier)
                          .refreshPetConnection();
                    }());
                  },
                  child: const Text('保存配置'),
                ),
              ],
            ),
          );
        },
      );
    } finally {
      petIdCtrl.dispose();
      endpointCtrl.dispose();
    }
  }

  Future<void> _showLocalWebhookSheet({
    required AppSettings settings,
    required Future<void> Function(AppSettings next) saveLocal,
  }) async {
    final urlCtrl = TextEditingController(text: settings.localWebhookUrl);
    final tokenCtrl = TextEditingController(text: settings.localWebhookToken);
    String? testFeedback;
    bool? testOk;
    var sendingTest = false;
    try {
      await showQingyaAdaptiveSheet<void>(
        context: context,
        desktopMaxWidth: 480,
        builder: (ctx) {
          return StatefulBuilder(
            builder: (ctx, setModalState) {
              final c = ctx.qingya;
              final rawUrl = urlCtrl.text.trim();
              final parsed = LocalWebhookConfig.parseValidUri(rawUrl);
              final nonLoopback =
                  parsed != null && !LocalWebhookConfig.isLoopbackUrl(rawUrl);
              return SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 10, 20, 22),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      '标准本地事件推送',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '状态快照变更与强提醒播报将以 JSON 格式通过 HTTP POST 推送至目标地址（协议见 docs/local-plugin-protocol.md）。',
                      style: TextStyle(
                        fontSize: 12,
                        color: c.textTertiary,
                        height: 1.45,
                      ),
                    ),
                    const SizedBox(height: 14),
                    TextField(
                      controller: urlCtrl,
                      onChanged: (_) => setModalState(() {}),
                      decoration: const InputDecoration(
                        labelText: '接收地址',
                        hintText: 'http://127.0.0.1:18765/events',
                      ),
                    ),
                    if (nonLoopback) ...[
                      const SizedBox(height: 6),
                      Text(
                        '提示：当前地址不是本机回环地址，请确认接收端可信。',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: c.working,
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    TextField(
                      controller: tokenCtrl,
                      obscureText: true,
                      decoration: const InputDecoration(
                        labelText: '访问令牌（可选）',
                        hintText: '填写后将以 Bearer Token 附带在请求头',
                      ),
                    ),
                    if (testFeedback != null) ...[
                      const SizedBox(height: 10),
                      Text(
                        testFeedback!,
                        style: TextStyle(
                          fontSize: 12,
                          color: (testOk ?? false) ? c.done : c.confirm,
                        ),
                      ),
                    ],
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton(
                            onPressed: sendingTest
                                ? null
                                : () async {
                                    setModalState(() {
                                      sendingTest = true;
                                      testFeedback = '正在发送测试事件…';
                                      testOk = null;
                                    });
                                    final res = await ref
                                        .read(
                                          desktopPresentationCoordinatorProvider
                                              .notifier,
                                        )
                                        .sendWebhookTest(
                                          overrideConfig: LocalWebhookConfig(
                                            enabled: true,
                                            url: urlCtrl.text.trim(),
                                            token: tokenCtrl.text.trim(),
                                          ),
                                        );
                                    if (!ctx.mounted) return;
                                    setModalState(() {
                                      sendingTest = false;
                                      testOk = res.ok;
                                      testFeedback = res.message;
                                    });
                                  },
                            child: const Text('发送测试事件'),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: FilledButton(
                            onPressed: () {
                              final nextUrl = urlCtrl.text.trim();
                              final nextToken = tokenCtrl.text.trim();
                              Navigator.of(ctx).pop();
                              unawaited(
                                saveLocal(
                                  settings.copyWith(
                                    localWebhookUrl: nextUrl,
                                    localWebhookToken: nextToken,
                                  ),
                                ),
                              );
                            },
                            child: const Text('保存'),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              );
            },
          );
        },
      );
    } finally {
      urlCtrl.dispose();
      tokenCtrl.dispose();
    }
  }

  Future<void> _checkForUpdate() async {
    if (_checkingUpdate || _downloading) return;
    setState(() {
      _checkingUpdate = true;
      _updateHint = '正在检查…';
    });
    try {
      final info = await ref.read(packageInfoProvider.future);
      final settings = ref.read(settingsProvider);
      final result = await _updater.checkLatest(
        info.version,
        serverBaseUrl: settings.demoMode ? null : settings.baseUrl,
        apiKey: settings.demoMode ? null : settings.apiKey,
      );
      if (!mounted) return;
      if (!result.ok) {
        setState(() => _updateHint = result.message ?? '检查失败');
        return;
      }
      if (!result.hasUpdate) {
        setState(() {
          _updateHint = '已是最新（${result.tag}）';
          _cachedInstallerPath = null;
          _cachedUpdateTag = null;
          _cachedUpdateResult = null;
        });
        return;
      }
      if (result.apkUrl == null || result.apkUrl!.isEmpty) {
        setState(() => _updateHint = '发现 ${result.tag}，但未找到安装包');
        return;
      }
      final cachedPath = await _updater.findCachedInstaller(
        tag: result.tag,
        expectedSize: result.assetSize,
      );
      if (!mounted) return;
      setState(() {
        _updateHint = cachedPath != null
            ? '已下载 ${result.tag}（可直接安装）'
            : '发现 ${result.tag}';
        _cachedUpdateResult = result;
        if (cachedPath != null) {
          _cachedInstallerPath = cachedPath;
          _cachedUpdateTag = result.tag;
        }
      });
      final action = await showQingyaAdaptiveSheet<_UpdateDialogAction>(
        context: context,
        desktopMaxWidth: 500,
        builder: (ctx) {
          final c = ctx.qingya;
          final notes = result.releaseNotes.isEmpty
              ? '当前版本 `${result.localVersion}`，是否下载并安装新版本？'
              : result.releaseNotes;
          final maxNotesH =
              (MediaQuery.sizeOf(ctx).height * 0.45).clamp(180.0, 400.0);
          return Padding(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '发现新版本 ${result.tag}',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                    if (cachedPath != null)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2.5,
                        ),
                        decoration: BoxDecoration(
                          color: c.doneSoft,
                          borderRadius:
                              BorderRadius.circular(QingyaRadius.pill),
                        ),
                        child: Text(
                          '已下载',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: c.done,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: maxNotesH),
                  child: SingleChildScrollView(
                    physics: const BouncingScrollPhysics(),
                    child: MarkdownBody(
                      data: notes,
                      selectable: true,
                      softLineBreak: true,
                      styleSheet: MarkdownStyleSheet(
                        p: TextStyle(
                          fontSize: 13,
                          height: 1.55,
                          color: c.textSecondary,
                        ),
                        h1: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                        h2: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                        h3: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                        strong: TextStyle(
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                        code: qingyaMonoStyle(
                          size: 12,
                          color: c.primaryDark,
                          tabular: false,
                        ).copyWith(backgroundColor: c.primarySoft),
                        codeblockDecoration: BoxDecoration(
                          color: c.surfaceSubtle,
                          borderRadius:
                              BorderRadius.circular(QingyaRadius.sm),
                        ),
                        codeblockPadding: const EdgeInsets.all(10),
                        blockquote: TextStyle(
                          fontSize: 12.5,
                          height: 1.5,
                          color: c.textTertiary,
                        ),
                        blockquoteDecoration: BoxDecoration(
                          border: Border(
                            left: BorderSide(color: c.primary, width: 3),
                          ),
                        ),
                        blockquotePadding:
                            const EdgeInsets.fromLTRB(10, 4, 0, 4),
                        listBullet: TextStyle(
                          fontSize: 13,
                          color: c.textSecondary,
                        ),
                        horizontalRuleDecoration: BoxDecoration(
                          border: Border(
                            top: BorderSide(color: c.divider, width: 1),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 18),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: () =>
                          Navigator.pop(ctx, _UpdateDialogAction.cancel),
                      child: const Text('稍后'),
                    ),
                    if (cachedPath != null) ...[
                      const SizedBox(width: 6),
                      TextButton(
                        onPressed: () =>
                            Navigator.pop(ctx, _UpdateDialogAction.redownload),
                        child: const Text('重新下载'),
                      ),
                    ],
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: () =>
                          Navigator.pop(ctx, _UpdateDialogAction.proceed),
                      child: Text(cachedPath != null ? '直接安装' : '下载安装'),
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      );
      if (!mounted) return;
      if (action == _UpdateDialogAction.proceed) {
        if (cachedPath != null) {
          await _installFromPath(cachedPath, result.tag);
        } else {
          await _downloadAndInstall(result);
        }
      } else if (action == _UpdateDialogAction.redownload) {
        await _downloadAndInstall(result, forceRedownload: true);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _updateHint = '检查失败：$e');
    } finally {
      if (mounted) setState(() => _checkingUpdate = false);
    }
  }

  Future<void> _installFromPath(String path, String tag) async {
    if (_installing) return;
    setState(() {
      _installing = true;
      _updateHint = '正在打开安装…';
      _cachedInstallerPath = path;
      _cachedUpdateTag = tag;
    });
    try {
      await _updater.installApk(path);
      if (!mounted) return;
      if (isQingyaDesktop) {
        setState(() => _updateHint = '安装程序已启动，即将退出轻芽以完成安装…');
        // 主动停止内置采集端并退出主程序，避免覆盖安装时文件被占用。
        unawaited(
          Future<void>.delayed(
            const Duration(milliseconds: 450),
            () => TrayController.instance.quit(),
          ),
        );
        return;
      }
      setState(() {
        _installing = false;
        _updateHint = '已调起系统安装（安装包已保留）';
      });
    } catch (e) {
      if (!mounted) return;
      final msg = '$e';
      final clearCached =
          msg.contains('安装包已损坏') || msg.contains('安装包不存在');
      setState(() {
        _installing = false;
        _updateHint = msg;
        if (clearCached) {
          _cachedInstallerPath = null;
        }
      });
      if (msg != '已取消安装') {
        ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(msg)));
      }
    }
  }

  Future<void> _downloadAndInstall(
    AppUpdateCheckResult result, {
    bool forceRedownload = false,
  }) async {
    final url = result.apkUrl;
    if (url == null || url.isEmpty || _installing) return;
    var exitingDesktop = false;
    setState(() {
      _downloading = true;
      _cancelDownload = false;
      _downloadProgress = 0;
      _updateHint = forceRedownload ? '正在重新下载…' : '下载中…';
      _cachedUpdateResult = result;
    });
    try {
      final file = await _updater.downloadApk(
        url: url,
        tag: result.tag,
        expectedSize: result.assetSize,
        authToken: result.authToken,
        forceRedownload: forceRedownload,
        isCancelled: () => _cancelDownload,
        onProgress: (received, total) {
          if (!mounted) return;
          setState(() {
            if (total != null && total > 0) {
              _downloadProgress = (received / total).clamp(0.0, 1.0);
              final mb = (received / 1024 / 1024).toStringAsFixed(1);
              final tmb = (total / 1024 / 1024).toStringAsFixed(1);
              _updateHint = '下载中 $mb / $tmb MB';
            } else {
              _downloadProgress = null;
              final mb = (received / 1024 / 1024).toStringAsFixed(1);
              _updateHint = '下载中 $mb MB';
            }
          });
        },
      );
      if (!mounted) return;
      // 落盘成功后立即记录缓存路径，若拉起系统安装器失败（如首次需授予未知来源权限）可直接复用安装。
      setState(() {
        _downloadProgress = 1;
        _installing = true;
        _cachedInstallerPath = file.path;
        _cachedUpdateTag = result.tag;
        _updateHint = '正在打开安装…';
      });
      await _updater.installApk(file.path);
      if (!mounted) return;
      if (isQingyaDesktop) {
        exitingDesktop = true;
        setState(() => _updateHint = '安装程序已启动，即将退出轻芽以完成安装…');
        unawaited(
          Future<void>.delayed(
            const Duration(milliseconds: 450),
            () => TrayController.instance.quit(),
          ),
        );
        return;
      }
      setState(() => _updateHint = '已调起系统安装（安装包已保留）');
    } catch (e) {
      if (!mounted) return;
      final msg = '$e';
      setState(() => _updateHint = msg);
      if (msg != '已取消下载' && msg != '已取消安装') {
        ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(msg)));
      }
    } finally {
      if (mounted) {
        setState(() {
          _downloading = false;
          _downloadProgress = null;
          if (!exitingDesktop) {
            _installing = false;
          }
        });
      }
    }
  }

  String _formatMinute(int totalMinutes) {
    final clamped = totalMinutes.clamp(0, 1439);
    final hh = (clamped ~/ 60).toString().padLeft(2, '0');
    final mm = (clamped % 60).toString().padLeft(2, '0');
    return '$hh:$mm';
  }

  Future<void> _pickDndTime({
    required AppSettings settings,
    required bool isStart,
    required Future<void> Function(AppSettings next) saveLocal,
  }) async {
    final cur =
        isStart ? settings.notifyDndStartMinute : settings.notifyDndEndMinute;
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: cur ~/ 60, minute: cur % 60),
      helpText: isStart ? '选择免打扰开始时间' : '选择免打扰结束时间',
      cancelText: '取消',
      confirmText: '确定',
    );
    if (picked == null || !mounted) return;
    final nextMin = picked.hour * 60 + picked.minute;
    await saveLocal(
      isStart
          ? settings.copyWith(notifyDndStartMinute: nextMin)
          : settings.copyWith(notifyDndEndMinute: nextMin),
    );
  }

  Future<void> _showDeviceNotifySheet({
    required AppSettings settings,
    required List<Machine> machines,
    required Future<void> Function(AppSettings next) saveLocal,
  }) async {
    final muted = <String>{...settings.notifyMutedMachines};
    final knownIds = {for (final m in machines) m.machineId};
    final extraMutedIds = [
      for (final id in settings.notifyMutedMachines)
        if (!knownIds.contains(id)) id,
    ];
    final sortedMachines = [...machines]..sort((a, b) {
        if (a.online != b.online) return a.online ? -1 : 1;
        return a.machineName.compareTo(b.machineName);
      });

    await showQingyaAdaptiveSheet<void>(
      context: context,
      desktopMaxWidth: 460,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            final c = ctx.qingya;
            final allIds = <String>[
              for (final m in sortedMachines) m.machineId,
              ...extraMutedIds,
            ];
            final allMuted = allIds.isNotEmpty &&
                allIds.every((id) => muted.contains(id));

            return SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 22),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Text(
                        '设备通知范围',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                      const Spacer(),
                      if (allIds.isNotEmpty)
                        TextButton(
                          onPressed: () => setModalState(() {
                            if (allMuted) {
                              muted.clear();
                            } else {
                              muted
                                ..clear()
                                ..addAll(allIds);
                            }
                          }),
                          child: Text(allMuted ? '全部开启' : '全部静音'),
                        ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '关闭某台设备后，不再弹出该设备的提醒；新接入设备默认开启。',
                    style: TextStyle(
                      fontSize: 12,
                      color: c.textTertiary,
                      height: 1.4,
                    ),
                  ),
                  const SizedBox(height: 12),
                  if (allIds.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 22),
                      child: Center(
                        child: Text(
                          '暂未接入设备',
                          style: TextStyle(
                            fontSize: 13,
                            color: c.textTertiary,
                          ),
                        ),
                      ),
                    )
                  else ...[
                    for (var i = 0; i < sortedMachines.length; i++) ...[
                      if (i > 0) Divider(height: 1, color: c.divider),
                      _SettingsSwitchRow(
                        label: sortedMachines[i].machineName,
                        subtitle:
                            '${platformDisplayName(sortedMachines[i].platform)} · ${sortedMachines[i].online ? '在线' : '离线'}',
                        dotColor:
                            sortedMachines[i].online ? c.online : c.offline,
                        value: !muted.contains(sortedMachines[i].machineId),
                        onChanged: (enabled) => setModalState(() {
                          if (enabled) {
                            muted.remove(sortedMachines[i].machineId);
                          } else {
                            muted.add(sortedMachines[i].machineId);
                          }
                        }),
                      ),
                    ],
                    for (final id in extraMutedIds) ...[
                      Divider(height: 1, color: c.divider),
                      _SettingsSwitchRow(
                        label: id,
                        subtitle: '已离线或未在列表中',
                        dotColor: c.offline,
                        value: !muted.contains(id),
                        onChanged: (enabled) => setModalState(() {
                          if (enabled) {
                            muted.remove(id);
                          } else {
                            muted.add(id);
                          }
                        }),
                      ),
                    ],
                  ],
                  const SizedBox(height: 16),
                  FilledButton(
                    onPressed: () {
                      Navigator.of(ctx).pop();
                      unawaited(
                        saveLocal(
                          settings.copyWith(
                            notifyMutedMachines: muted.toList(),
                          ),
                        ),
                      );
                    },
                    child: const Text('保存'),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _showAgentNotifySheet({
    required AppSettings settings,
    required List<String> activeAgents,
    required Future<void> Function(AppSettings next) saveLocal,
  }) async {
    final muted = <String>{
      for (final a in settings.notifyMutedAgents) a.trim().toLowerCase(),
    };
    final primaryAgents = <String>[];
    final seen = <String>{};
    void addPrimary(String raw) {
      final norm = raw.trim().toLowerCase();
      if (norm.isEmpty || !seen.add(norm)) return;
      primaryAgents.add(norm);
    }

    for (final a in activeAgents) {
      addPrimary(a);
    }
    for (final a in defaultUsageAgentOptions) {
      addPrimary(a);
    }
    for (final a in muted) {
      addPrimary(a);
    }
    final extraAgents = [
      for (final a in knownUsageAgentSlugs)
        if (!seen.contains(a)) a,
    ];
    var showMore = false;

    await showQingyaAdaptiveSheet<void>(
      context: context,
      desktopMaxWidth: 480,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            final c = ctx.qingya;
            final shown = showMore
                ? <String>[...primaryAgents, ...extraAgents]
                : primaryAgents;
            final allMuted =
                shown.isNotEmpty && shown.every((a) => muted.contains(a));

            return SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 22),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Text(
                        '渠道通知范围',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                      const Spacer(),
                      TextButton(
                        onPressed: () => setModalState(() {
                          if (allMuted) {
                            muted.clear();
                          } else {
                            muted
                              ..clear()
                              ..addAll(shown);
                          }
                        }),
                        child: Text(allMuted ? '全部开启' : '全部静音'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '深色表示开启提醒，点击可静音对应渠道；未列出的新渠道默认开启。',
                    style: TextStyle(
                      fontSize: 12,
                      color: c.textTertiary,
                      height: 1.4,
                    ),
                  ),
                  const SizedBox(height: 14),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final ag in shown)
                        FilterPill(
                          label: agentDisplayName(ag),
                          selected: !muted.contains(ag),
                          dotColor: c.agentColor(ag),
                          onTap: () => setModalState(() {
                            if (muted.contains(ag)) {
                              muted.remove(ag);
                            } else {
                              muted.add(ag);
                            }
                          }),
                        ),
                    ],
                  ),
                  if (extraAgents.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        onPressed: () =>
                            setModalState(() => showMore = !showMore),
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 4,
                          ),
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        icon: Icon(
                          showMore
                              ? Icons.expand_less_rounded
                              : Icons.expand_more_rounded,
                          size: 16,
                        ),
                        label: Text(
                          showMore
                              ? '收起更多渠道'
                              : '展开全部渠道（+${extraAgents.length}）',
                          style: const TextStyle(fontSize: 12.5),
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  FilledButton(
                    onPressed: () {
                      Navigator.of(ctx).pop();
                      unawaited(
                        saveLocal(
                          settings.copyWith(
                            notifyMutedAgents: muted.toList(),
                          ),
                        ),
                      );
                    },
                    child: const Text('保存'),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final wide = isWideLayout(context);
    final settings = ref.watch(settingsProvider);
    final snapshot = ref.watch(statusRepositoryProvider);
    final reportedAgents = ref.watch(
      usageRepositoryProvider.select((s) => s.availableAgents),
    );
    final activeAgents = <String>[
      ...reportedAgents,
      for (final sess in snapshot.sessions) sess.agent,
    ];

    Future<void> saveLocal(AppSettings next) async {
      await ref.read(settingsProvider.notifier).save(next);
      if (!mounted) return;
      setState(() {
        _monitorStatus = MonitorBridge.lastStatus;
        _desktopMonitor = DesktopMonitorController.instance.state;
      });
    }

    Future<void> save(AppSettings next) async {
      await ref.read(settingsProvider.notifier).save(next);
      await ref.read(statusRepositoryProvider.notifier).refresh();
      await _refreshMonitorLabel();
    }

    final anyStateEnabled =
        settings.notifyConfirm || settings.notifyWorking || settings.notifyDone;
    final notifySummary = !settings.notifyEnabled
        ? '已暂停全部提醒，重新开启后保留下方设置'
        : (!anyStateEnabled
            ? '总开关已开，请在下方为需要的状态选择提醒方式'
            : '需确认${settings.notifyConfirmLevel.labelZh} · 工作中${settings.notifyWorkingLevel.labelZh} · 已完成${settings.notifyDoneLevel.labelZh}');

    final mutedMachineCount = settings.notifyMutedMachines.length;
    final mutedAgentCount = settings.notifyMutedAgents.length;
    final deviceScopeLabel =
        mutedMachineCount == 0 ? '全部设备' : '已静音 $mutedMachineCount 台';
    final agentScopeLabel =
        mutedAgentCount == 0 ? '全部渠道' : '已静音 $mutedAgentCount 个';

    final hasDiagnostics = _desktopMonitor.pid != null ||
        _desktopMonitor.binaryPath.isNotEmpty ||
        _desktopMonitor.configPath.isNotEmpty;

    final list = ListView(
      physics: const BouncingScrollPhysics(),
      padding: EdgeInsets.fromLTRB(
        wide ? 24 : 16,
        wide ? 18 : 14,
        wide ? 24 : 16,
        MediaQuery.paddingOf(context).bottom + 32,
      ),
      children: [
        QingyaDisconnectBanner(
          connected: snapshot.connected,
          error: snapshot.error,
          onRetry: () => ref.read(statusRepositoryProvider.notifier).refresh(),
        ),
        const QingyaSectionCaption('连接'),
        QingyaGroupCard(
          children: [
            _SettingsValueRow(
              icon: Icons.dns_outlined,
              label: '服务地址',
              value: settings.baseUrl.isEmpty ? '未配置' : settings.baseUrl,
              onTap: () => context.push('/setup'),
            ),
            Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
            _SettingsValueRow(
              icon: Icons.key_outlined,
              label: '访问密钥',
              value: settings.apiKey.isEmpty ? '未配置' : '••••••••••••',
              onTap: () => context.push('/setup'),
            ),
            Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
            _SettingsValueRow(
              icon: isQingyaDesktop
                  ? Icons.desktop_windows_outlined
                  : Icons.notifications_active_outlined,
              label: isQingyaDesktop ? '桌面驻留' : '后台监测',
              value: isQingyaDesktop
                  ? (settings.desktopPresenterMode == DesktopPresenterMode.tray
                      ? '仅系统托盘'
                      : '${settings.desktopPresenterMode.labelZh}与托盘')
                  : _monitorStatus,
              onTap: isQingyaDesktop ? null : _refreshMonitorLabel,
            ),
          ],
        ),
        if (isDesktopMonitorSupported) ...[
          const SizedBox(height: 20),
          const QingyaSectionCaption('本机监测'),
          QingyaGroupCard(
            children: [
              _SettingsSwitchRow(
                label: '自动监测本机',
                subtitle: '连接服务后自动采集本机活跃会话与用量',
                value: settings.desktopMonitorEnabled,
                onChanged: (value) =>
                    save(settings.copyWith(desktopMonitorEnabled: value)),
              ),
              Divider(height: 1, indent: 16, endIndent: 16, color: c.divider),
              _SettingsValueRow(
                icon: _desktopMonitor.running
                    ? Icons.play_circle_outline_rounded
                    : Icons.pause_circle_outline_rounded,
                label: '运行状态',
                value: _desktopMonitor.statusLabel,
                accentValue: _desktopMonitor.running,
                onTap: settings.desktopMonitorEnabled && !settings.demoMode
                    ? () => unawaited(DesktopMonitorController.instance.restart())
                    : null,
              ),
              if ((_desktopMonitor.lastError ?? '').isNotEmpty) ...[
                Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                  child: Text(
                    _desktopMonitor.lastError!,
                    style: TextStyle(
                      fontSize: 12,
                      color: c.confirm,
                      height: 1.45,
                    ),
                  ),
                ),
              ],
            ],
          ),
          if (hasDiagnostics) ...[
            const SizedBox(height: 10),
            QingyaCollapsibleSection(
              title: '诊断信息',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_desktopMonitor.pid != null)
                    _DiagRow(
                      label: '进程编号',
                      value: '${_desktopMonitor.pid}',
                    ),
                  if (_desktopMonitor.binaryPath.isNotEmpty)
                    _DiagRow(
                      label: '监测程序',
                      value: _desktopMonitor.binaryPath,
                    ),
                  if (_desktopMonitor.configPath.isNotEmpty)
                    _DiagRow(
                      label: '配置文件',
                      value: _desktopMonitor.configPath,
                    ),
                ],
              ),
            ),
          ],
        ],
        if (isDesktopPresenterSupported) ...[
          const SizedBox(height: 20),
          const QingyaSectionCaption('桌面展示与插件'),
          QingyaGroupCard(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      '桌面常驻形态',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                        color: c.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      settings.desktopPresenterMode.descriptionZh,
                      style: TextStyle(
                        fontSize: 12,
                        color: c.textTertiary,
                        height: 1.35,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: SegmentedToggle<DesktopPresenterMode>(
                        value: !isQingyaDesktop &&
                                settings.desktopPresenterMode ==
                                    DesktopPresenterMode.island
                            ? DesktopPresenterMode.tray
                            : settings.desktopPresenterMode,
                        options: [
                          if (isQingyaDesktop)
                            (DesktopPresenterMode.island, '灵动岛'),
                          (DesktopPresenterMode.dshPet, '桌宠'),
                          (DesktopPresenterMode.tray, '仅托盘'),
                        ],
                        onChanged: (mode) =>
                            saveLocal(settings.copyWith(desktopPresenterMode: mode)),
                      ),
                    ),
                  ],
                ),
              ),
              if (settings.desktopPresenterMode ==
                  DesktopPresenterMode.dshPet) ...[
                Divider(height: 1, indent: 16, endIndent: 16, color: c.divider),
                _SettingsValueRow(
                  icon: _petRuntime.isRunning
                      ? Icons.pets_rounded
                      : (_petRuntime.phase == DshPetRuntimePhase.error
                          ? Icons.error_outline_rounded
                          : Icons.download_for_offline_outlined),
                  label: '桌宠状态',
                  value: _petRuntime.statusLabel,
                  accentValue: _petRuntime.isRunning,
                ),
                if (_petRuntime.phase == DshPetRuntimePhase.downloading ||
                    _petRuntime.phase == DshPetRuntimePhase.extracting)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 2, 16, 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        ClipRRect(
                          borderRadius:
                              BorderRadius.circular(QingyaRadius.pill),
                          child: LinearProgressIndicator(
                            value: _petRuntime.downloadProgress,
                            minHeight: 4,
                            color: c.primary,
                            backgroundColor: c.surfaceSubtle,
                          ),
                        ),
                        if (_petRuntime.phase == DshPetRuntimePhase.downloading)
                          Align(
                            alignment: Alignment.centerRight,
                            child: TextButton(
                              onPressed:
                                  DshPetRuntimeManager.instance.cancelDownload,
                              child: Text(
                                '取消下载',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: c.textSecondary,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                if ((_petRuntime.lastError ?? '').isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                    child: Text(
                      _petRuntime.lastError!,
                      style: TextStyle(
                        fontSize: 12,
                        color: c.confirm,
                        height: 1.4,
                      ),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 2, 16, 12),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      if (!_petRuntime.isInstalled &&
                          !_petRuntime.externalMode &&
                          !_petRuntime.isBusy)
                        FilledButton.tonalIcon(
                          onPressed: () => unawaited(_installAndStartPet()),
                          icon: const Icon(Icons.download_rounded, size: 16),
                          label: const Text('一键下载并启用'),
                        ),
                      if ((_petRuntime.isInstalled || _petRuntime.externalMode) &&
                          !_petRuntime.isRunning &&
                          !_petRuntime.isBusy)
                        FilledButton.tonalIcon(
                          onPressed: () =>
                              unawaited(_startOrRestartPet(restart: false)),
                          icon: const Icon(Icons.play_arrow_rounded, size: 16),
                          label: Text(
                            _petRuntime.externalMode ? '连接外部桌宠' : '启动桌宠',
                          ),
                        ),
                      if (_petRuntime.isRunning) ...[
                        OutlinedButton.icon(
                          onPressed: _testingPetBubble
                              ? null
                              : () => unawaited(_testPetBubble()),
                          icon: const Icon(
                            Icons.chat_bubble_outline_rounded,
                            size: 15,
                          ),
                          label: const Text('测试气泡'),
                        ),
                        OutlinedButton.icon(
                          onPressed: () =>
                              unawaited(_startOrRestartPet(restart: true)),
                          icon: const Icon(Icons.refresh_rounded, size: 15),
                          label: const Text('重启'),
                        ),
                      ],
                      if (_petRuntime.isInstalled && !_petRuntime.isBusy)
                        TextButton(
                          onPressed: () => unawaited(
                            DshPetRuntimeManager.instance.uninstallRuntime(),
                          ),
                          child: Text(
                            '清理运行包',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: c.textTertiary,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
                _SettingsValueRow(
                  icon: Icons.tune_rounded,
                  label: '桌宠高级配置',
                  value: settings.dshPetCustomEndpoint.isNotEmpty
                      ? '外部直连 · ${settings.dshPetTargetId}'
                      : '内置托管 · ${settings.dshPetTargetId}',
                  onTap: () => unawaited(
                    _showPetAdvancedSheet(
                      settings: settings,
                      saveLocal: saveLocal,
                    ),
                  ),
                ),
              ],
              Divider(height: 1, indent: 16, endIndent: 16, color: c.divider),
              _SettingsSwitchRow(
                label: '标准本地事件推送',
                subtitle: settings.localWebhookEnabled
                    ? (_webhookStatus.lastError ??
                        (_webhookStatus.sentCount > 0
                            ? '已推送 ${_webhookStatus.sentCount} 次（最近：${_webhookStatus.lastEventType ?? '-'}）'
                            : (settings.localWebhookUrl.isEmpty
                                ? '已开启，请先配置接收地址'
                                : '运行中，状态变化与提醒将自动推送')))
                    : '将状态快照与强提醒以标准 JSON 推送至本机其他插件',
                value: settings.localWebhookEnabled,
                onChanged: (value) =>
                    saveLocal(settings.copyWith(localWebhookEnabled: value)),
              ),
              Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
              _SettingsValueRow(
                icon: Icons.webhook_rounded,
                label: '推送地址与测试',
                value: settings.localWebhookUrl.isEmpty
                    ? '未配置'
                    : settings.localWebhookUrl,
                accentValue:
                    settings.localWebhookEnabled && _webhookStatus.sentCount > 0,
                onTap: () => unawaited(
                  _showLocalWebhookSheet(
                    settings: settings,
                    saveLocal: saveLocal,
                  ),
                ),
              ),
            ],
          ),
        ],
        const SizedBox(height: 20),
        const QingyaSectionCaption('通知提醒'),
        QingyaGroupCard(
          children: [
            _SettingsSwitchRow(
              label: '接收通知',
              subtitle: notifySummary,
              value: settings.notifyEnabled,
              onChanged: (value) =>
                  saveLocal(settings.copyWith(notifyEnabled: value)),
            ),
            IgnorePointer(
              ignoring: !settings.notifyEnabled,
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 160),
                opacity: settings.notifyEnabled ? 1.0 : 0.45,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Divider(
                      height: 1,
                      indent: 16,
                      endIndent: 16,
                      color: c.divider,
                    ),
                    _NotifyLevelRow(
                      label: '需确认',
                      dotColor: c.confirm,
                      value: settings.notifyConfirmLevel,
                      onChanged: (level) => saveLocal(
                        settings.copyWith(notifyConfirmLevel: level),
                      ),
                    ),
                    Divider(
                      height: 1,
                      indent: 16,
                      endIndent: 16,
                      color: c.divider,
                    ),
                    _NotifyLevelRow(
                      label: '工作中',
                      dotColor: c.working,
                      value: settings.notifyWorkingLevel,
                      onChanged: (level) => saveLocal(
                        settings.copyWith(notifyWorkingLevel: level),
                      ),
                    ),
                    Divider(
                      height: 1,
                      indent: 16,
                      endIndent: 16,
                      color: c.divider,
                    ),
                    _NotifyLevelRow(
                      label: '已完成',
                      dotColor: c.done,
                      value: settings.notifyDoneLevel,
                      onChanged: (level) => saveLocal(
                        settings.copyWith(notifyDoneLevel: level),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 2, 16, 10),
                      child: Text(
                        isQingyaDesktop
                            ? (settings.dshPetEnabled
                                ? '强提醒：桌宠弹出播报气泡 · 静默：仅同步工作状态 · 关闭：不提醒'
                                : '强提醒：灵动岛弹出播报 · 静默：仅顶部微光与列表更新 · 关闭：不提醒')
                            : '强提醒：横幅响铃震动 · 静默：仅安静入通知栏 · 关闭：不提醒',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: c.textTertiary,
                          height: 1.35,
                        ),
                      ),
                    ),
                    Divider(
                      height: 1,
                      indent: 16,
                      endIndent: 16,
                      color: c.divider,
                    ),
                    _SettingsValueRow(
                      icon: Icons.dns_outlined,
                      label: '设备范围',
                      value: deviceScopeLabel,
                      accentValue: mutedMachineCount > 0,
                      onTap: () => unawaited(
                        _showDeviceNotifySheet(
                          settings: settings,
                          machines: snapshot.machines,
                          saveLocal: saveLocal,
                        ),
                      ),
                    ),
                    Divider(
                      height: 1,
                      indent: 46,
                      endIndent: 16,
                      color: c.divider,
                    ),
                    _SettingsValueRow(
                      icon: Icons.hub_outlined,
                      label: '渠道范围',
                      value: agentScopeLabel,
                      accentValue: mutedAgentCount > 0,
                      onTap: () => unawaited(
                        _showAgentNotifySheet(
                          settings: settings,
                          activeAgents: activeAgents,
                          saveLocal: saveLocal,
                        ),
                      ),
                    ),
                    if (!isQingyaDesktop) ...[
                      Divider(
                        height: 1,
                        indent: 16,
                        endIndent: 16,
                        color: c.divider,
                      ),
                      _SettingsSwitchRow(
                        label: '应用在前台时不弹窗',
                        subtitle: '正在查看轻芽时避免系统横幅重复打断',
                        value: settings.notifyMuteInForeground,
                        onChanged: (value) => saveLocal(
                          settings.copyWith(notifyMuteInForeground: value),
                        ),
                      ),
                    ],
                    Divider(
                      height: 1,
                      indent: 16,
                      endIndent: 16,
                      color: c.divider,
                    ),
                    _SettingsSwitchRow(
                      label: '免打扰时段',
                      subtitle: settings.notifyDndEnabled
                          ? '每日 ${_formatMinute(settings.notifyDndStartMinute)} — ${_formatMinute(settings.notifyDndEndMinute)} 暂停推送'
                          : '在指定时段内暂停提醒',
                      value: settings.notifyDndEnabled,
                      onChanged: (value) => saveLocal(
                        settings.copyWith(notifyDndEnabled: value),
                      ),
                    ),
                    if (settings.notifyDndEnabled) ...[
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                        child: Row(
                          children: [
                            Expanded(
                              child: _TimeSlotButton(
                                label: '开始',
                                timeText: _formatMinute(
                                  settings.notifyDndStartMinute,
                                ),
                                onTap: () => unawaited(
                                  _pickDndTime(
                                    settings: settings,
                                    isStart: true,
                                    saveLocal: saveLocal,
                                  ),
                                ),
                              ),
                            ),
                            Padding(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 10),
                              child: Text(
                                '至',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: c.textTertiary,
                                ),
                              ),
                            ),
                            Expanded(
                              child: _TimeSlotButton(
                                label: '结束',
                                timeText: _formatMinute(
                                  settings.notifyDndEndMinute,
                                ),
                                onTap: () => unawaited(
                                  _pickDndTime(
                                    settings: settings,
                                    isStart: false,
                                    saveLocal: saveLocal,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Divider(
                        height: 1,
                        indent: 16,
                        endIndent: 16,
                        color: c.divider,
                      ),
                      _SettingsSwitchRow(
                        label: '允许「需确认」穿透免打扰',
                        subtitle: '等待审批或提问时仍及时提醒',
                        value: settings.notifyDndAllowConfirm,
                        onChanged: (value) => saveLocal(
                          settings.copyWith(notifyDndAllowConfirm: value),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 20),
        const QingyaSectionCaption('外观'),
        QingyaGroupCard(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              child: wide
                  ? Row(
                      children: [
                        Expanded(
                          child: Text(
                            '主题模式',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w500,
                              color: c.textPrimary,
                            ),
                          ),
                        ),
                        SegmentedToggle<AppThemeMode>(
                          value: settings.themeMode,
                          options: const [
                            (AppThemeMode.system, '跟随系统'),
                            (AppThemeMode.light, '浅色'),
                            (AppThemeMode.dark, '深色'),
                          ],
                          onChanged: (mode) =>
                              save(settings.copyWith(themeMode: mode)),
                        ),
                      ],
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          '主题模式',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                            color: c.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 10),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: SegmentedToggle<AppThemeMode>(
                            value: settings.themeMode,
                            options: const [
                              (AppThemeMode.system, '跟随系统'),
                              (AppThemeMode.light, '浅色'),
                              (AppThemeMode.dark, '深色'),
                            ],
                            onChanged: (mode) =>
                                save(settings.copyWith(themeMode: mode)),
                          ),
                        ),
                      ],
                    ),
            ),
            Divider(height: 1, indent: 16, endIndent: 16, color: c.divider),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              child: wide
                  ? Row(
                      children: [
                        Expanded(
                          child: Text(
                            '色板风格',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w500,
                              color: c.textPrimary,
                            ),
                          ),
                        ),
                        SegmentedToggle<AppColorPreset>(
                          value: settings.colorPreset,
                          options: const [
                            (AppColorPreset.neutral, '石墨纸白'),
                            (AppColorPreset.slate, '冷岩薄雾'),
                            (AppColorPreset.warm, '森墨暖砂'),
                          ],
                          onChanged: (preset) =>
                              save(settings.copyWith(colorPreset: preset)),
                        ),
                      ],
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          '色板风格',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                            color: c.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 10),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: SegmentedToggle<AppColorPreset>(
                            value: settings.colorPreset,
                            options: const [
                              (AppColorPreset.neutral, '石墨纸白'),
                              (AppColorPreset.slate, '冷岩薄雾'),
                              (AppColorPreset.warm, '森墨暖砂'),
                            ],
                            onChanged: (preset) =>
                                save(settings.copyWith(colorPreset: preset)),
                          ),
                        ),
                      ],
                    ),
            ),
          ],
        ),
        const SizedBox(height: 20),
        const QingyaSectionCaption('关于与更新'),
        QingyaGroupCard(
          children: [
            _SettingsValueRow(
              icon: Icons.layers_outlined,
              label: '灵动岛预览',
              value: '查看 4 种形态',
              onTap: () => context.push('/island-preview'),
            ),
            Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
            _SettingsValueRow(
              icon: Icons.info_outline_rounded,
              label: '版本',
              value: ref.watch(packageInfoProvider).when(
                    data: (info) => info.versionWithBuild,
                    loading: () => '…',
                    error: (_, __) => 'v0.5.0',
                  ),
            ),
            Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
            _SettingsValueRow(
              icon: Icons.system_update_alt_rounded,
              label: '检查更新',
              value: _downloading
                  ? (_updateHint ?? '下载中…')
                  : (_checkingUpdate
                      ? '检查中…'
                      : (_updateHint ?? '检查新版本')),
              onTap: (_checkingUpdate || _downloading || _installing)
                  ? null
                  : _checkForUpdate,
            ),
            if (_downloading)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 2, 16, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(QingyaRadius.pill),
                      child: LinearProgressIndicator(
                        value: _downloadProgress,
                        minHeight: 4,
                        color: c.primary,
                        backgroundColor: c.surfaceSubtle,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton(
                        onPressed: () => setState(() => _cancelDownload = true),
                        child: Text(
                          '取消下载',
                          style: TextStyle(
                            fontSize: 12.5,
                            color: c.textSecondary,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            if (!_downloading &&
                _cachedInstallerPath != null &&
                _cachedUpdateTag != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 2, 16, 12),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: c.surfaceSubtle.withValues(alpha: 0.75),
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    border: Border.all(color: c.hairline),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.install_mobile_rounded,
                        size: 17,
                        color: c.done,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '安装包已就绪（$_cachedUpdateTag）',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w500,
                            color: c.textPrimary,
                          ),
                        ),
                      ),
                      if (_cachedUpdateResult != null) ...[
                        TextButton(
                          onPressed: (_checkingUpdate || _installing)
                              ? null
                              : () => unawaited(
                                    _downloadAndInstall(
                                      _cachedUpdateResult!,
                                      forceRedownload: true,
                                    ),
                                  ),
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            minimumSize: const Size(0, 32),
                          ),
                          child: const Text('重下', style: TextStyle(fontSize: 12)),
                        ),
                        const SizedBox(width: 4),
                      ],
                      FilledButton(
                        onPressed: (_checkingUpdate || _installing)
                            ? null
                            : () => unawaited(
                                  _installFromPath(
                                    _cachedInstallerPath!,
                                    _cachedUpdateTag!,
                                  ),
                                ),
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          minimumSize: const Size(0, 32),
                        ),
                        child: Text(
                          _installing ? '启动中…' : '直接安装',
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            if (settings.demoMode) ...[
              Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
              _SettingsValueRow(
                icon: Icons.logout_rounded,
                label: '演示模式',
                value: '退出并连接真实服务',
                accentValue: true,
                onTap: () async {
                  await save(settings.copyWith(demoMode: false));
                  if (context.mounted) context.go('/welcome');
                },
              ),
            ],
          ],
        ),
      ],
    );

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: '设置',
            maxWidth: 760,
            leading: !wide
                ? QingyaHeaderIconButton(
                    icon: Icons.arrow_back_ios_new_rounded,
                    tooltip: '返回',
                    onTap: () => context.canPop()
                        ? context.pop()
                        : context.go('/home'),
                  )
                : null,
          ),
          Expanded(
            child: wide
                ? Align(
                    alignment: Alignment.topCenter,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 760),
                      child: list,
                    ),
                  )
                : list,
          ),
        ],
      ),
    );
  }
}

class _SettingsValueRow extends StatelessWidget {
  const _SettingsValueRow({
    required this.icon,
    required this.label,
    required this.value,
    this.onTap,
    this.accentValue = false,
  });

  final IconData icon;
  final String label;
  final String value;
  final VoidCallback? onTap;
  final bool accentValue;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return InkWell(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 50),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
          child: Row(
            children: [
              Icon(icon, size: 18, color: c.textSecondary),
              const SizedBox(width: 12),
              Text(
                label,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                  color: c.textPrimary,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight:
                        accentValue ? FontWeight.w600 : FontWeight.w400,
                    color: accentValue ? c.primary : c.textSecondary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              if (onTap != null) ...[
                const SizedBox(width: 6),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 17,
                  color: c.textTertiary,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _SettingsSwitchRow extends StatelessWidget {
  const _SettingsSwitchRow({
    required this.label,
    required this.value,
    required this.onChanged,
    this.subtitle,
    this.dotColor,
  });

  final String label;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;
  final Color? dotColor;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 52),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
        child: Row(
          children: [
            if (dotColor != null) ...[
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: dotColor,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                      color: c.textPrimary,
                    ),
                  ),
                  if (subtitle != null && subtitle!.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle!,
                      style: TextStyle(
                        fontSize: 12,
                        color: c.textTertiary,
                        height: 1.35,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 12),
            Switch(value: value, onChanged: onChanged),
          ],
        ),
      ),
    );
  }
}

class _NotifyLevelRow extends StatelessWidget {
  const _NotifyLevelRow({
    required this.label,
    required this.dotColor,
    required this.value,
    required this.onChanged,
  });

  final String label;
  final Color dotColor;
  final NotificationLevel value;
  final ValueChanged<NotificationLevel> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 52),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 9, 14, 9),
        child: Row(
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                color: value.isEnabled
                    ? dotColor
                    : dotColor.withValues(alpha: 0.32),
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                  color: value.isEnabled ? c.textPrimary : c.textSecondary,
                ),
              ),
            ),
            const SizedBox(width: 8),
            SegmentedToggle<NotificationLevel>(
              compact: true,
              value: value,
              options: const [
                (NotificationLevel.off, '关闭'),
                (NotificationLevel.silent, '静默'),
                (NotificationLevel.alert, '强提醒'),
              ],
              onChanged: onChanged,
            ),
          ],
        ),
      ),
    );
  }
}

class _TimeSlotButton extends StatelessWidget {
  const _TimeSlotButton({
    required this.label,
    required this.timeText,
    required this.onTap,
  });

  final String label;
  final String timeText;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Material(
      color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.72 : 0.85),
      borderRadius: BorderRadius.circular(QingyaRadius.sm),
      child: InkWell(
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          child: Row(
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  color: c.textTertiary,
                ),
              ),
              const Spacer(),
              Text(
                timeText,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: c.textPrimary,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DiagRow extends StatelessWidget {
  const _DiagRow({
    required this.label,
    required this.value,
  });

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 72,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                color: c.textTertiary,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: SelectableText(
              value,
              style: qingyaMonoStyle(
                size: 11.5,
                color: c.textSecondary,
                tabular: false,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
