import 'dart:async';

import 'package:animations/animations.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/desktop/desktop_monitor.dart';
import '../../data/desktop/desktop_notifier_controller.dart';
import '../../data/desktop/desktop_platform.dart';
import '../../data/monitor/monitor_bridge.dart';
import '../../data/prefs/active_connection.dart';
import '../../data/prefs/package_info_provider.dart';
import '../../data/prefs/settings_store.dart';
import '../../data/repo/mcp_repository.dart';
import '../../data/repo/skill_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../data/repo/usage_repository.dart';
import '../../data/update/app_update_controller.dart';
import '../../domain/formatters.dart';
import '../../domain/mcp_models.dart';
import '../../domain/models.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/changelog_sheet.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/smooth_scroll.dart';
import '../widgets/mcp/mcp_common_widgets.dart';
import '../widgets/mcp/mcp_settings_sheet.dart';
import '../widgets/prototype_widgets.dart';
import '../widgets/skills/skill_common_widgets.dart';
import 'welcome_page.dart';

enum _UpdateDialogAction { cancel, backgroundDownload, proceed, redownload }

/// 设置页统一二级分组（桌面端与手机端共用同一套主页入口 + 二级子页收纳体系）。
enum SettingsSection {
  connection,
  gateway,
  skills,
  notifications,
  appearance,
  about,
}

SettingsSection? parseSettingsSection(String? raw) {
  return switch (raw?.trim().toLowerCase()) {
    'connection' => SettingsSection.connection,
    'gateway' || 'mcp' => SettingsSection.gateway,
    'skills' || 'skill' => SettingsSection.skills,
    'notifications' || 'notify' => SettingsSection.notifications,
    'appearance' || 'theme' => SettingsSection.appearance,
    'about' || 'update' => SettingsSection.about,
    _ => null,
  };
}

/// 桌面侧栏再次点击「设置」时递增，用于将二级子页平滑收回设置主页。
final settingsHubResetTickProvider = StateProvider<int>((ref) => 0);

/// 设置页：
/// - 桌面宽屏与手机窄屏统一采用二级收纳：主页展示带实时摘要的分组入口，点选进入对应子页
/// - MCP 网关全局策略、单机开关、密钥与令牌统一纳入「MCP 网关」子页管理
class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({
    super.key,
    this.section,
    this.onOpenLocalDataDir,
    this.onRestartDesktopMonitor,
    this.onOpenGatewayAfterSwitch,
  });

  final SettingsSection? section;
  final Future<bool> Function()? onOpenLocalDataDir;
  final Future<void> Function()? onRestartDesktopMonitor;
  final VoidCallback? onOpenGatewayAfterSwitch;

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage>
    with WidgetsBindingObserver {
  String _monitorStatus = MonitorBridge.lastStatus;
  bool? _notificationPermission = MonitorBridge.notificationPermissionGranted;
  bool? _ignoringBatteryOptimizations =
      MonitorBridge.ignoringBatteryOptimizations;
  late final AppUpdateController _updateCtrl;
  bool _sendingTestNotify = false;
  bool _switchingMode = false;
  SettingsSection? _activeSection;
  bool _reverseSection = false;
  bool _notifiedAboutVisible = false;

  Future<void> _sendTestDesktopNotification() async {
    if (_sendingTestNotify) return;
    setState(() => _sendingTestNotify = true);
    try {
      final result = await ref
          .read(desktopNotifierControllerProvider)
          .sendTestNotification();
      if (!mounted) return;
      final text = result.ok
          ? '已发送测试通知，若未弹出请检查系统通知权限或专注助手'
          : '发送失败：${result.error ?? '未知错误'}';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(text)),
      );
    } finally {
      if (mounted) setState(() => _sendingTestNotify = false);
    }
  }

  Future<void> _sendTestMobileNotification() async {
    if (_sendingTestNotify) return;
    setState(() => _sendingTestNotify = true);
    try {
      final result = await MonitorBridge.sendTestNotification();
      await _refreshMobileSystemStatus();
      if (!mounted) return;
      final text = result.ok
          ? '已发送测试通知，若未弹出请检查系统通知权限或免打扰设置'
          : '发送失败：${result.error ?? '未知错误'}';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(text)),
      );
    } finally {
      if (mounted) setState(() => _sendingTestNotify = false);
    }
  }

  Future<void> _openMobileNotificationSettings() async {
    final ok = await MonitorBridge.openNotificationSettings();
    if (!mounted || ok) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('无法打开系统通知设置，请在手机系统设置中手动查找轻芽')),
    );
  }

  Future<void> _openMobileBatterySettings() async {
    final ok = await MonitorBridge.openBatteryOptimizationSettings();
    if (!mounted || ok) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('无法打开电池优化设置，请在手机系统设置中设为无限制')),
    );
  }

  Future<void> _refreshMobileSystemStatus() async {
    if (isQingyaDesktop || !MonitorBridge.isSupported) return;
    await MonitorBridge.status();
    if (!mounted) return;
    setState(() {
      _notificationPermission = MonitorBridge.notificationPermissionGranted;
      _ignoringBatteryOptimizations =
          MonitorBridge.ignoringBatteryOptimizations;
    });
  }

  Future<void> _refreshMonitorLabel() async {
    final s = ref.read(settingsProvider);
    await MonitorBridge.apply(s);
    if (!mounted) return;
    setState(() {
      _monitorStatus = MonitorBridge.lastStatus;
      _notificationPermission = MonitorBridge.notificationPermissionGranted;
      _ignoringBatteryOptimizations =
          MonitorBridge.ignoringBatteryOptimizations;
    });
  }

  Future<void> _openLocalDataDir() async {
    final opener =
        widget.onOpenLocalDataDir ?? DesktopMonitorController.instance.openLocalDataDir;
    final ok = await opener();
    if (!mounted) return;
    if (!ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('无法打开本地数据库目录，可复制路径手动查看')),
      );
    }
  }

  Future<void> _restartDesktopMonitor() async {
    final restarter =
        widget.onRestartDesktopMonitor ?? DesktopMonitorController.instance.restart;
    await restarter();
  }

  void _openOnlineSetup() {
    final router = GoRouter.maybeOf(context);
    if (router != null) {
      unawaited(router.push('/setup'));
    } else {
      unawaited(
        Navigator.of(context).push(
          MaterialPageRoute<void>(builder: (_) => const SetupPage()),
        ),
      );
    }
  }

  Future<void> _handleSwitchConnectionMode(ConnectionMode target) async {
    if (_switchingMode) return;
    final settings = ref.read(settingsProvider);
    if (!settings.demoMode && settings.connectionMode == target) return;

    if (target == ConnectionMode.online && !settings.hasOnlineCredentials) {
      _openOnlineSetup();
      return;
    }

    setState(() => _switchingMode = true);
    try {
      final activeConn = ref.read(activeConnectionProvider);
      final connectedClients = activeConn.demoMode
          ? const <MCPClientSetupStatus>[]
          : await ref
              .read(mcpGatewayRepositoryProvider.notifier)
              .detectConnectedLocalGatewayClients(
                machineId:
                    activeConn.isLocalMode ? activeConn.localMachineId : null,
              );

      if (target == ConnectionMode.local) {
        await ref.read(settingsProvider.notifier).enableLocalMode();
      } else {
        await ref.read(settingsProvider.notifier).switchToOnlineMode();
      }

      if (!mounted) return;
      setState(() => _switchingMode = false);

      if (connectedClients.isNotEmpty) {
        final goGateway = await showGatewayModeSwitchReminderDialog(
          context,
          clients: connectedClients,
          targetMode: target,
        );
        if (!mounted || !goGateway) return;
        final customNav = widget.onOpenGatewayAfterSwitch;
        if (customNav != null) {
          customNav();
        } else {
          navigateToMcpGateway(context, ref, tabIndex: kMcpTabClients);
        }
      }
    } finally {
      if (mounted && _switchingMode) {
        setState(() => _switchingMode = false);
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _activeSection = widget.section;
    WidgetsBinding.instance.addObserver(this);
    _updateCtrl = ref.read(appUpdateControllerProvider.notifier);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _syncAboutVisibility(_activeSection == SettingsSection.about);
      if (ref.read(activeConnectionProvider).isConfigured) {
        unawaited(
          ref.read(mcpGatewayRepositoryProvider.notifier).ensureInitialized(),
        );
        unawaited(
          ref.read(skillRepositoryProvider.notifier).ensureInitialized(),
        );
      }
      _refreshMonitorLabel();
    });
  }

  @override
  void didUpdateWidget(covariant SettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.section != oldWidget.section) {
      _activeSection = widget.section;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _syncAboutVisibility(_activeSection == SettingsSection.about);
      });
    }
  }

  void _syncAboutVisibility(bool visible) {
    if (_notifiedAboutVisible == visible) return;
    _notifiedAboutVisible = visible;
    _updateCtrl.setSettingsPageVisible(visible);
  }

  void _openSection(SettingsSection? next) {
    if (_activeSection == next) return;
    final prev = _activeSection;
    setState(() {
      if (next == null) {
        _reverseSection = true;
      } else if (prev == null) {
        _reverseSection = false;
      } else {
        _reverseSection = next.index < prev.index;
      }
      _activeSection = next;
    });
    _syncAboutVisibility(next == SettingsSection.about);
    if (next == SettingsSection.gateway &&
        ref.read(activeConnectionProvider).isConfigured) {
      unawaited(
        ref.read(mcpGatewayRepositoryProvider.notifier).ensureInitialized(),
      );
    } else if (next == SettingsSection.skills &&
        ref.read(settingsProvider).isConfigured) {
      unawaited(
        ref.read(skillRepositoryProvider.notifier).ensureInitialized(),
      );
    }
  }

  void _handleBack(bool wide) {
    if (_activeSection != null) {
      if (!wide && widget.section != null && context.canPop()) {
        context.pop();
        return;
      }
      _openSection(null);
      if (wide && widget.section != null) {
        final router = GoRouter.maybeOf(context);
        if (router != null) {
          router.go('/settings');
        }
      }
      return;
    }
    if (context.canPop()) {
      context.pop();
    } else {
      context.go('/home');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 从系统通知或电池设置页切回时，立即刷新权限与保活状态显示。
    if (state == AppLifecycleState.resumed) {
      unawaited(_refreshMobileSystemStatus());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _syncAboutVisibility(false);
    super.dispose();
  }

  Future<void> _checkForUpdate() async {
    final cur = ref.read(appUpdateControllerProvider);
    if (cur.isChecking || cur.isDownloading || cur.isInstalling) return;
    final info = await ref.read(packageInfoProvider.future);
    final conn = ref.read(activeConnectionProvider);
    final useOnlineServer = conn.isOnlineMode && conn.canRequestApi;
    final outcome = await _updateCtrl.checkForUpdate(
      currentVersion: info.version,
      serverBaseUrl: useOnlineServer ? conn.baseUrl : null,
      apiKey: useOnlineServer ? conn.apiKey : null,
    );
    if (!mounted || outcome == null) return;
    final result = outcome.result;
    if (!result.ok || !result.hasUpdate || !result.hasDownloadSource) {
      return;
    }
    final cachedPath = outcome.cachedInstallerPath;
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
              if (cachedPath == null && result.effectiveSources.length > 1) ...[
                const SizedBox(height: 6),
                Text(
                  '下载时会自动并发测速 ${result.effectiveSources.length} 个候选源，优选最快节点；离开设置页也会在后台继续。',
                  style: TextStyle(
                    fontSize: 12,
                    color: c.textTertiary,
                    height: 1.4,
                  ),
                ),
              ],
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
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                runSpacing: 8,
                children: [
                  TextButton(
                    onPressed: () =>
                        Navigator.pop(ctx, _UpdateDialogAction.cancel),
                    child: const Text('稍后'),
                  ),
                  if (cachedPath != null)
                    TextButton(
                      onPressed: () =>
                          Navigator.pop(ctx, _UpdateDialogAction.redownload),
                      child: const Text('重新下载'),
                    )
                  else
                    OutlinedButton(
                      onPressed: () => Navigator.pop(
                        ctx,
                        _UpdateDialogAction.backgroundDownload,
                      ),
                      child: const Text('后台下载'),
                    ),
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
        await _installReadyUpdate();
      } else {
        unawaited(_updateCtrl.startDownload(result));
      }
    } else if (action == _UpdateDialogAction.backgroundDownload) {
      unawaited(_updateCtrl.startDownload(result, backgroundOnly: true));
    } else if (action == _UpdateDialogAction.redownload) {
      unawaited(_updateCtrl.startDownload(result, forceRedownload: true));
    }
  }

  Future<void> _installReadyUpdate() async {
    final err = await _updateCtrl.installReady();
    if (!mounted || err == null) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(err)));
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
                          agent: ag,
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
    return ShellFreezeConsumer(builder: _buildContent);
  }

  Widget _buildContent(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final wide = isWideLayout(context);
    ref.listen<int>(settingsHubResetTickProvider, (prev, next) {
      if (prev != next && _activeSection != null && mounted) {
        _openSection(null);
      }
    });
    final settings = ref.watch(settingsProvider);
    final activeConn = ref.watch(activeConnectionProvider);
    final desktopMonitor = ref.watch(desktopMonitorStateProvider);
    final isLocalMode = activeConn.isLocalMode;
    final mcpState = ref.watch(mcpGatewayRepositoryProvider);
    final skillState = ref.watch(skillRepositoryProvider);
    ref.watch(
      statusRepositoryProvider.select(
        (s) => (
          connected: s.connected,
          error: s.error,
          machineNames: s.machineNamesSignature,
          agents: ({for (final sess in s.sessions) sess.agent}.toList()..sort())
              .join(','),
        ),
      ),
    );
    final snapshot = ref.read(statusRepositoryProvider);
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
      final nextMonitorStatus = MonitorBridge.lastStatus;
      if (_monitorStatus != nextMonitorStatus) {
        setState(() {
          _monitorStatus = nextMonitorStatus;
        });
      }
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

    final desktopResidenceLabel = switch ((
      settings.islandEnabled,
      settings.desktopNotifyChannel,
    )) {
      (true, DesktopNotifyChannel.native) => '灵动岛与系统通知',
      (true, DesktopNotifyChannel.island) => '灵动岛与托盘',
      (false, DesktopNotifyChannel.native) => '托盘与系统通知',
      (false, DesktopNotifyChannel.island) => '仅系统托盘',
    };

    final effectiveLocalBaseUrl = activeConn.baseUrl.isNotEmpty
        ? activeConn.baseUrl
        : desktopMonitor.localBaseUrl;
    final effectiveLocalDataDir = activeConn.localDataDir.isNotEmpty
        ? activeConn.localDataDir
        : (desktopMonitor.localDataDir.isNotEmpty
            ? desktopMonitor.localDataDir
            : DesktopMonitorController.instance.localDataDirPath);
    final effectiveLocalDbPath = activeConn.localDbPath.isNotEmpty
        ? activeConn.localDbPath
        : (desktopMonitor.localDbPath.isNotEmpty
            ? desktopMonitor.localDbPath
            : DesktopMonitorController.instance.localDbPath);
    final effectiveLocalError =
        (activeConn.error ?? desktopMonitor.lastError ?? '').trim();

    final hasDiagnostics = desktopMonitor.pid != null ||
        desktopMonitor.binaryPath.isNotEmpty ||
        desktopMonitor.configPath.isNotEmpty ||
        (isLocalMode && effectiveLocalDataDir.isNotEmpty);

    final versionLabel = ref.watch(packageInfoProvider).when(
          data: (info) => info.versionWithBuild,
          loading: () => '…',
          error: (_, __) => 'v0.5.0',
        );

    final themeLabel = switch (settings.themeMode) {
      AppThemeMode.system => '跟随系统',
      AppThemeMode.light => '浅色',
      AppThemeMode.dark => '深色',
    };
    final colorPresetLabel = switch (settings.colorPreset) {
      AppColorPreset.neutral => '石墨纸白',
      AppColorPreset.slate => '冷岩薄雾',
      AppColorPreset.warm => '森墨暖砂',
    };

    final connectionCard = QingyaGroupCard(
      children: [
        _SettingsValueRow(
          icon: Icons.dns_outlined,
          label: '服务地址',
          value: settings.baseUrl.isEmpty ? '未配置' : settings.baseUrl,
          onTap: _openOnlineSetup,
        ),
        Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
        _SettingsValueRow(
          icon: Icons.key_outlined,
          label: '访问密钥',
          value: settings.apiKey.isEmpty ? '未配置' : '••••••••••••',
          onTap: _openOnlineSetup,
        ),
        Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
        _SettingsValueRow(
          icon: isQingyaDesktop
              ? Icons.desktop_windows_outlined
              : Icons.notifications_active_outlined,
          label: isQingyaDesktop ? '桌面驻留' : '后台监测',
          value: isQingyaDesktop ? desktopResidenceLabel : _monitorStatus,
          onTap: isQingyaDesktop ? null : _refreshMonitorLabel,
        ),
      ],
    );

    final notificationsCard = QingyaGroupCard(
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
                if (isQingyaDesktop) ...[
                  Divider(
                    height: 1,
                    indent: 16,
                    endIndent: 16,
                    color: c.divider,
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    child: wide
                        ? Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '桌面提醒方式',
                                      style: TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w500,
                                        color: c.textPrimary,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      settings.desktopNotifyChannel ==
                                              DesktopNotifyChannel.native
                                          ? '走系统原生通知，可与顶栏灵动岛并存'
                                          : '在顶栏灵动岛弹出播报，不发系统弹窗',
                                      style: TextStyle(
                                            fontSize: 12,
                                            color: c.textTertiary,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                  SegmentedToggle<DesktopNotifyChannel>(
                                    value: settings.desktopNotifyChannel,
                                    options: const [
                                      (DesktopNotifyChannel.island, '灵动岛'),
                                      (DesktopNotifyChannel.native, '系统通知'),
                                    ],
                                    onChanged: (channel) => saveLocal(
                                      settings.copyWith(
                                        desktopNotifyChannel: channel,
                                      ),
                                    ),
                                  ),
                                ],
                              )
                            : Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Text(
                                    '桌面提醒方式',
                                    style: TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w500,
                                      color: c.textPrimary,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    settings.desktopNotifyChannel ==
                                            DesktopNotifyChannel.native
                                        ? '走系统原生通知，可与顶栏灵动岛并存'
                                        : '在顶栏灵动岛弹出播报，不发系统弹窗',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: c.textTertiary,
                                    ),
                                  ),
                                  const SizedBox(height: 10),
                                  Align(
                                    alignment: Alignment.centerLeft,
                                    child:
                                        SegmentedToggle<DesktopNotifyChannel>(
                                      value: settings.desktopNotifyChannel,
                                      options: const [
                                        (DesktopNotifyChannel.island, '灵动岛'),
                                        (DesktopNotifyChannel.native, '系统通知'),
                                      ],
                                      onChanged: (channel) => saveLocal(
                                        settings.copyWith(
                                          desktopNotifyChannel: channel,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                      ),
                      if (settings.desktopNotifyChannel ==
                              DesktopNotifyChannel.island &&
                          !settings.islandEnabled)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  '顶栏灵动岛已关闭，当前不会弹出岛上播报',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: c.confirm,
                                    height: 1.35,
                                  ),
                                ),
                              ),
                              TextButton(
                                onPressed: () => saveLocal(
                                  settings.copyWith(
                                    desktopNotifyChannel:
                                        DesktopNotifyChannel.native,
                                  ),
                                ),
                                style: TextButton.styleFrom(
                                  padding:
                                      const EdgeInsets.symmetric(horizontal: 8),
                                  minimumSize: const Size(0, 28),
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                ),
                                child: const Text(
                                  '切换为系统通知',
                                  style: TextStyle(fontSize: 12),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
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
                            ? (settings.desktopNotifyChannel ==
                                    DesktopNotifyChannel.native
                                ? '强提醒：系统横幅与提示音 · 静默：仅安静入通知中心 · 关闭：不提醒'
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
                    if (!isQingyaDesktop ||
                        settings.desktopNotifyChannel ==
                            DesktopNotifyChannel.native) ...[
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
                    if (isQingyaDesktop &&
                        settings.desktopNotifyChannel ==
                            DesktopNotifyChannel.native) ...[
                      Divider(
                        height: 1,
                        indent: 16,
                        endIndent: 16,
                        color: c.divider,
                      ),
                      _SettingsValueRow(
                        icon: Icons.notifications_active_outlined,
                        label: '发送测试通知',
                        value: _sendingTestNotify ? '发送中…' : '立即测试',
                        accentValue: true,
                        onTap: _sendingTestNotify
                            ? null
                            : () => unawaited(_sendTestDesktopNotification()),
                      ),
                    ] else if (!isQingyaDesktop && MonitorBridge.isSupported) ...[
                      Divider(
                        height: 1,
                        indent: 16,
                        endIndent: 16,
                        color: c.divider,
                      ),
                      _SettingsValueRow(
                        icon: Icons.notifications_active_outlined,
                        label: '发送测试通知',
                        value: _sendingTestNotify ? '发送中…' : '立即测试',
                        accentValue: true,
                        onTap: _sendingTestNotify
                            ? null
                            : () => unawaited(_sendTestMobileNotification()),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            if (!isQingyaDesktop && MonitorBridge.isSupported) ...[
              Divider(
                height: 1,
                indent: 16,
                endIndent: 16,
                color: c.divider,
              ),
              _SettingsValueRow(
                icon: Icons.tune_outlined,
                label: '系统通知设置',
                value: switch (_notificationPermission) {
                  true => '已授权',
                  false => '未授权，去开启',
                  null => '前往设置',
                },
                accentValue: _notificationPermission == false,
                onTap: () => unawaited(_openMobileNotificationSettings()),
              ),
              Divider(
                height: 1,
                indent: 16,
                endIndent: 16,
                color: c.divider,
              ),
              _SettingsValueRow(
                icon: Icons.battery_saver_outlined,
                label: '电池后台保活',
                value: switch (_ignoringBatteryOptimizations) {
                  true => '已放行',
                  false => '建议设为无限制',
                  null => '前往设置',
                },
                accentValue: _ignoringBatteryOptimizations != true,
                onTap: () => unawaited(_openMobileBatterySettings()),
              ),
            ],
          ],
        );

    final appearanceCard = QingyaGroupCard(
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
                          saveLocal(settings.copyWith(themeMode: mode)),
                      onChangedWithOrigin: (mode, origin) {
                        final scope = QingyaThemeToggleScope.maybeOf(context);
                        if (scope?.onSetThemeMode != null) {
                          scope!.onSetThemeMode!(mode, origin: origin);
                        } else {
                          unawaited(
                            saveLocal(settings.copyWith(themeMode: mode)),
                          );
                        }
                      },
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
                            saveLocal(settings.copyWith(themeMode: mode)),
                        onChangedWithOrigin: (mode, origin) {
                          final scope = QingyaThemeToggleScope.maybeOf(context);
                          if (scope?.onSetThemeMode != null) {
                            scope!.onSetThemeMode!(mode, origin: origin);
                          } else {
                            unawaited(
                              saveLocal(settings.copyWith(themeMode: mode)),
                            );
                          }
                        },
                      ),
                    ),
                  ],
                ),
        ),
        const QingyaDashedDivider(horizontalIndent: 16),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: wide
              ? Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '色板风格',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w500,
                              color: c.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 5),
                          _PaletteSwatchRow(
                            preset: settings.colorPreset,
                            isDark: c.isDark,
                          ),
                        ],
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
                          saveLocal(settings.copyWith(colorPreset: preset)),
                    ),
                  ],
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Text(
                          '色板风格',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                            color: c.textPrimary,
                          ),
                        ),
                        const SizedBox(width: 10),
                        _PaletteSwatchRow(
                          preset: settings.colorPreset,
                          isDark: c.isDark,
                        ),
                      ],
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
                            saveLocal(settings.copyWith(colorPreset: preset)),
                      ),
                    ),
                  ],
                ),
        ),
        const QingyaDashedDivider(horizontalIndent: 16),
        _SettingsSwitchRow(
          label: '状态小芽',
          subtitle: isQingyaDesktop
              ? '在灵动岛展示每日状态小芽；关闭后仍正常保留顶栏灵动岛'
              : '在总览顶栏展示每日状态小芽',
          value: settings.islandSproutEnabled,
          onChanged: (value) =>
              saveLocal(settings.copyWith(islandSproutEnabled: value)),
        ),
        const QingyaDashedDivider(horizontalIndent: 16),
        _SettingsSwitchRow(
          label: '精简动效',
          subtitle: '收敛位移、弹性与循环动效，并与系统“减弱动态效果”联动生效',
          value: settings.reducedMotion,
          onChanged: (value) =>
              saveLocal(settings.copyWith(reducedMotion: value)),
        ),
      ],
    );

    final showIslandPreview = wide || isQingyaDesktop;
    final update = ref.watch(appUpdateControllerProvider);

    Widget buildReadyInstallerCard() {
      final redownloadBtn = update.checkResult == null
          ? null
          : TextButton(
              onPressed: (update.isChecking || update.isInstalling)
                  ? null
                  : () => unawaited(
                        _updateCtrl.startDownload(
                          update.checkResult!,
                          forceRedownload: true,
                        ),
                      ),
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                minimumSize: const Size(0, 34),
              ),
              child: const Text('重下', style: TextStyle(fontSize: 12.5)),
            );
      final installBtn = FilledButton(
        onPressed: (update.isChecking || update.isInstalling)
            ? null
            : () => unawaited(_installReadyUpdate()),
        style: FilledButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          minimumSize: const Size(0, 34),
        ),
        child: Text(
          update.isInstalling ? '启动中…' : '直接安装',
          style: const TextStyle(fontSize: 12.5),
        ),
      );
      final titleRow = Row(
        children: [
          Icon(
            Icons.install_mobile_rounded,
            size: 17,
            color: c.done,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '安装包已就绪（${update.tag}）',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: c.textPrimary,
              ),
            ),
          ),
        ],
      );

      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 2, 16, 12),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: c.surfaceSubtle.withValues(alpha: 0.75),
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
            border: Border.all(color: c.hairline),
          ),
          child: wide
              ? Row(
                  children: [
                    Expanded(child: titleRow),
                    if (redownloadBtn != null) ...[
                      redownloadBtn,
                      const SizedBox(width: 4),
                    ],
                    installBtn,
                  ],
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    titleRow,
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        if (redownloadBtn != null) ...[
                          redownloadBtn,
                          const SizedBox(width: 6),
                        ],
                        installBtn,
                      ],
                    ),
                  ],
                ),
        ),
      );
    }

    final aboutCard = QingyaGroupCard(
      children: [
        _SettingsValueRow(
          icon: Icons.info_outline_rounded,
          label: '版本',
          value: versionLabel,
        ),
        Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
        _SettingsValueRow(
          icon: Icons.system_update_alt_rounded,
          label: '检查更新',
          value: update.settingsValueLabel,
          onTap: (update.isChecking || update.isDownloading || update.isInstalling)
              ? null
              : _checkForUpdate,
        ),
        Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
        _SettingsValueRow(
          icon: Icons.history_rounded,
          label: '更新日志',
          value: '查看历史版本',
          onTap: () => unawaited(
            showChangelogSheet(
              context,
              highlightVersion: update.checkResult?.hasUpdate == true
                  ? update.tag
                  : null,
            ),
          ),
        ),
        const QingyaDashedDivider(horizontalIndent: 16),
        _SettingsSwitchRow(
          label: '自动检查更新',
          subtitle: '启动后延迟静默检查一次，之后每 6 小时自动检查',
          value: settings.autoCheckUpdates,
          onChanged: (value) =>
              saveLocal(settings.copyWith(autoCheckUpdates: value)),
        ),
        if (update.isDownloading)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 2, 16, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(QingyaRadius.pill),
                  child: LinearProgressIndicator(
                    value: update.progress,
                    minHeight: 4,
                    color: c.primary,
                    backgroundColor: c.surfaceSubtle,
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            update.downloadDetailLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: c.textSecondary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '离开此页仍会在后台继续下载',
                            style: TextStyle(
                              fontSize: 11,
                              color: c.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    TextButton(
                      onPressed: _updateCtrl.cancelDownload,
                      child: Text(
                        '取消下载',
                        style: TextStyle(
                          fontSize: 12.5,
                          color: c.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        if (update.isReady) buildReadyInstallerCard(),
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
    );

    final activeSection = _activeSection;
    final pageTitle = switch (activeSection) {
      SettingsSection.connection => '连接与服务',
      SettingsSection.gateway => 'MCP 网关',
      SettingsSection.skills => '技能管理',
      SettingsSection.notifications => '通知提醒',
      SettingsSection.appearance => '外观与显示',
      SettingsSection.about => '关于与更新',
      null => '设置',
    };

    final connectionBrief = settings.demoMode
        ? '演示模式'
        : (isLocalMode
            ? '本地单机 · ${activeConn.isStarting ? '正在启动本机服务…' : (effectiveLocalError.isNotEmpty ? '启动失败' : desktopMonitor.statusLabel)}'
            : (settings.baseUrl.isEmpty
                ? '未配置服务地址'
                : '${settings.baseUrl} · ${isDesktopMonitorSupported ? desktopMonitor.statusLabel : _monitorStatus}'));
    final gatewayBrief = buildMcpGatewaySettingsSummary(mcpState);
    final skillsBrief = buildSkillSettingsSummary(skillState);
    final notifyBrief = !settings.notifyEnabled
        ? '已暂停全部提醒'
        : (settings.notifyDndEnabled
            ? '已开启提醒 · 含免打扰时段'
            : (anyStateEnabled
                ? '需确认${settings.notifyConfirmLevel.labelZh} · 工作中${settings.notifyWorkingLevel.labelZh}'
                : '总开关已开 · 未选提醒状态'));
    final appearanceBrief = [
      themeLabel,
      colorPresetLabel,
      if (settings.reducedMotion) '精简动效',
      if (isQingyaDesktop && !settings.islandEnabled) '灵动岛已关',
      if (!settings.islandSproutEnabled) '状态小芽已关',
    ].join(' · ');
    final aboutBrief = update.isDownloading
        ? (update.progressPercent != null
            ? '后台下载中 ${update.progressPercent}%'
            : '正在优选更新源…')
        : (update.isReady
            ? '安装包已就绪（${update.tag}）'
            : versionLabel);

    final modeSwitchSection = <Widget>[
      if (isLocalModeSupported) ...[
        const QingyaSectionCaption('运行模式'),
        QingyaGroupCard(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '运行模式',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                            color: c.textPrimary,
                          ),
                        ),
                      ),
                      if (_switchingMode) ...[
                        SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: c.primary,
                          ),
                        ),
                        const SizedBox(width: 10),
                      ],
                      IgnorePointer(
                        ignoring: _switchingMode,
                        child: SegmentedToggle<ConnectionMode>(
                          compact: true,
                          value: settings.connectionMode,
                          options: const [
                            (ConnectionMode.local, '本地单机'),
                            (ConnectionMode.online, '联机服务端'),
                          ],
                          onChanged: (next) =>
                              unawaited(_handleSwitchConnectionMode(next)),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    isLocalMode
                        ? '当前直接在本机运行内置服务，支持随时热切换至联机服务端，无需重启应用。'
                        : '当前连接远端服务端进行多设备同步，可随时热切换回本地单机模式，已保存的联机凭据会完整保留。',
                    style: TextStyle(
                      fontSize: 12,
                      color: c.textTertiary,
                      height: 1.45,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 20),
      ],
    ];

    void copyValue(String label, String text) {
      final trimmed = text.trim();
      if (trimmed.isEmpty) return;
      unawaited(Clipboard.setData(ClipboardData(text: trimmed)));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已复制$label')),
      );
    }

    final localServiceSection = <Widget>[
      const QingyaSectionCaption('本地服务'),
      QingyaGroupCard(
        children: [
          _SettingsValueRow(
            icon: activeConn.isStarting
                ? Icons.sync_rounded
                : (desktopMonitor.running
                    ? Icons.play_circle_outline_rounded
                    : Icons.pause_circle_outline_rounded),
            label: '运行状态',
            value: activeConn.isStarting
                ? '正在启动本机服务…'
                : (effectiveLocalError.isNotEmpty
                    ? '启动失败'
                    : desktopMonitor.statusLabel),
            accentValue: activeConn.isReady && desktopMonitor.running,
          ),
          Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
          _SettingsValueRow(
            icon: Icons.lan_outlined,
            label: '回环地址',
            value: effectiveLocalBaseUrl.isNotEmpty
                ? effectiveLocalBaseUrl
                : '等待分配',
            onTap: effectiveLocalBaseUrl.isNotEmpty
                ? () => copyValue('回环地址', effectiveLocalBaseUrl)
                : null,
          ),
          Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
          _SettingsValueRow(
            icon: Icons.storage_outlined,
            label: '本地数据库',
            value: effectiveLocalDbPath.isNotEmpty
                ? effectiveLocalDbPath
                : '默认数据目录',
            onTap: effectiveLocalDbPath.isNotEmpty
                ? () => copyValue('本地数据库路径', effectiveLocalDbPath)
                : null,
          ),
          if (effectiveLocalError.isNotEmpty) ...[
            Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
              child: Text(
                effectiveLocalError,
                style: TextStyle(
                  fontSize: 12,
                  color: c.confirm,
                  height: 1.45,
                ),
              ),
            ),
          ],
          Divider(height: 1, indent: 16, endIndent: 16, color: c.divider),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
            child: Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  onPressed: () => unawaited(_openLocalDataDir()),
                  icon: const Icon(Icons.folder_open_outlined, size: 16),
                  label: const Text('打开本地数据库目录'),
                ),
                OutlinedButton.icon(
                  onPressed: () => unawaited(_restartDesktopMonitor()),
                  icon: const Icon(Icons.restart_alt_rounded, size: 16),
                  label: const Text('重启本机服务'),
                ),
              ],
            ),
          ),
        ],
      ),
      const SizedBox(height: 10),
      Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        decoration: BoxDecoration(
          color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.55 : 0.8),
          borderRadius: BorderRadius.circular(QingyaRadius.md),
          border: Border.all(color: c.hairline),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(
                Icons.info_outline_rounded,
                size: 15,
                color: c.textSecondary,
              ),
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Text(
                '本地数据库与联机数据相互隔离。后续切换至联机服务端时，本机用量会从代理日志自动回填，也可打开上方目录手动搬迁本地数据库。',
                style: TextStyle(
                  fontSize: 12,
                  color: c.textSecondary,
                  height: 1.5,
                ),
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 20),
      const QingyaSectionCaption('本机监测'),
      QingyaGroupCard(
        children: [
          _SettingsSwitchRow(
            label: '自动监测本机',
            subtitle: '本地单机模式依赖内置本机服务与采集进程，需保持开启',
            value: true,
            onChanged: null,
          ),
        ],
      ),
      if (hasDiagnostics) ...[
        const SizedBox(height: 10),
        QingyaCollapsibleSection(
          title: '诊断信息',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (desktopMonitor.pid != null)
                _DiagRow(
                  label: '进程编号',
                  value: '${desktopMonitor.pid}',
                ),
              if (effectiveLocalDataDir.isNotEmpty)
                _DiagRow(
                  label: '数据目录',
                  value: effectiveLocalDataDir,
                ),
              if (desktopMonitor.binaryPath.isNotEmpty)
                _DiagRow(
                  label: '服务程序',
                  value: desktopMonitor.binaryPath,
                ),
              if (desktopMonitor.configPath.isNotEmpty)
                _DiagRow(
                  label: '配置文件',
                  value: desktopMonitor.configPath,
                ),
            ],
          ),
        ),
      ],
      const SizedBox(height: 20),
      const QingyaSectionCaption('联机服务端凭据'),
      QingyaGroupCard(
        children: [
          _SettingsValueRow(
            icon: Icons.cloud_outlined,
            label: '已保存的服务地址',
            value: settings.hasOnlineCredentials
                ? settings.baseUrl
                : '未配置，点击填写并连接',
            onTap: _openOnlineSetup,
          ),
        ],
      ),
    ];

    final desktopMonitorSection = <Widget>[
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
              icon: desktopMonitor.running
                  ? Icons.play_circle_outline_rounded
                  : Icons.pause_circle_outline_rounded,
              label: '运行状态',
              value: desktopMonitor.statusLabel,
              accentValue: desktopMonitor.running,
              onTap: settings.desktopMonitorEnabled && !settings.demoMode
                  ? () => unawaited(_restartDesktopMonitor())
                  : null,
            ),
            if ((desktopMonitor.lastError ?? '').isNotEmpty) ...[
              Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                child: Text(
                  desktopMonitor.lastError!,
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
                if (desktopMonitor.pid != null)
                  _DiagRow(
                    label: '进程编号',
                    value: '${desktopMonitor.pid}',
                  ),
                if (desktopMonitor.binaryPath.isNotEmpty)
                  _DiagRow(
                    label: '监测程序',
                    value: desktopMonitor.binaryPath,
                  ),
                if (desktopMonitor.configPath.isNotEmpty)
                  _DiagRow(
                    label: '配置文件',
                    value: desktopMonitor.configPath,
                  ),
              ],
            ),
          ),
        ],
      ],
    ];

    final desktopIslandSection = <Widget>[
      if (isQingyaDesktop || showIslandPreview) ...[
        const SizedBox(height: 20),
        const QingyaSectionCaption('桌面灵动岛'),
        QingyaGroupCard(
          children: [
            if (isQingyaDesktop)
              _SettingsSwitchRow(
                label: '启用顶栏灵动岛',
                subtitle: '主窗口收起后按需拉起屏顶状态胶囊；关闭后仅驻留系统托盘，零额外进程',
                value: settings.islandEnabled,
                onChanged: (value) =>
                    saveLocal(settings.copyWith(islandEnabled: value)),
              ),
            if (isQingyaDesktop && showIslandPreview)
              Divider(height: 1, indent: 16, endIndent: 16, color: c.divider),
            if (showIslandPreview)
              _SettingsValueRow(
                icon: Icons.layers_outlined,
                label: '灵动岛预览',
                value: '查看 4 种形态',
                onTap: () => context.push('/island-preview'),
              ),
          ],
        ),
      ],
    ];

    final screenWidth = MediaQuery.sizeOf(context).width;
    final splitSettings = wide && screenWidth >= 1560;
    final effectiveSection =
        splitSettings ? (activeSection ?? SettingsSection.connection) : activeSection;

    String sectionTitle(SettingsSection? sec) => switch (sec) {
          SettingsSection.connection => '连接与服务',
          SettingsSection.gateway => 'MCP 网关',
          SettingsSection.skills => '技能管理',
          SettingsSection.notifications => '通知提醒',
          SettingsSection.appearance => '外观与显示',
          SettingsSection.about => '关于与更新',
          null => '设置',
        };

    List<Widget> buildHubChildren({SettingsSection? selectedSection}) => [
          if (!splitSettings)
            QingyaDisconnectBanner(
              connected: snapshot.connected,
              error: snapshot.error,
              connection: activeConn,
              onRetry: () =>
                  ref.read(statusRepositoryProvider.notifier).refresh(),
              onRetryLocalStart: () => unawaited(_restartDesktopMonitor()),
            ),
          const QingyaSectionCaption('服务与网关'),
          QingyaGroupCard(
            children: [
              _SettingsHubEntryRow(
                icon: Icons.dns_outlined,
                accent: c.primary,
                title: '连接与服务',
                subtitle: connectionBrief,
                selected: selectedSection == SettingsSection.connection,
                showChevron: !splitSettings,
                onTap: () => _openSection(SettingsSection.connection),
              ),
              const QingyaDashedDivider(horizontalIndent: 16),
              _SettingsHubEntryRow(
                icon: Icons.hub_outlined,
                accent: c.done,
                title: 'MCP 网关',
                subtitle: gatewayBrief,
                selected: selectedSection == SettingsSection.gateway,
                showChevron: !splitSettings,
                onTap: () => _openSection(SettingsSection.gateway),
              ),
              const QingyaDashedDivider(horizontalIndent: 16),
              _SettingsHubEntryRow(
                icon: Icons.auto_awesome_outlined,
                accent: c.primary,
                title: '技能管理',
                subtitle: skillsBrief,
                selected: selectedSection == SettingsSection.skills,
                showChevron: !splitSettings,
                onTap: () => _openSection(SettingsSection.skills),
              ),
            ],
          ),
          const SizedBox(height: 18),
          const QingyaSectionCaption('通用'),
          QingyaGroupCard(
            children: [
              _SettingsHubEntryRow(
                icon: Icons.notifications_none_rounded,
                accent: c.working,
                title: '通知提醒',
                subtitle: notifyBrief,
                selected: selectedSection == SettingsSection.notifications,
                showChevron: !splitSettings,
                onTap: () => _openSection(SettingsSection.notifications),
              ),
              const QingyaDashedDivider(horizontalIndent: 16),
              _SettingsHubEntryRow(
                icon: Icons.palette_outlined,
                accent: c.agentClaude,
                title: '外观与显示',
                subtitle: appearanceBrief,
                selected: selectedSection == SettingsSection.appearance,
                showChevron: !splitSettings,
                onTap: () => _openSection(SettingsSection.appearance),
              ),
              const QingyaDashedDivider(horizontalIndent: 16),
              _SettingsHubEntryRow(
                icon: Icons.info_outline_rounded,
                accent: c.agentPi,
                title: '关于与更新',
                subtitle: aboutBrief,
                accentSubtitle: update.isDownloading || update.isReady,
                selected: selectedSection == SettingsSection.about,
                showChevron: !splitSettings,
                onTap: () => _openSection(SettingsSection.about),
              ),
            ],
          ),
          if (settings.demoMode) ...[
            const SizedBox(height: 18),
            QingyaGroupCard(
              children: [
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
            ),
          ],
        ];

    List<Widget> buildSectionChildren(SettingsSection sec) => switch (sec) {
          SettingsSection.connection => [
              QingyaDisconnectBanner(
                connected: snapshot.connected,
                error: snapshot.error,
                connection: activeConn,
                onRetry: () =>
                    ref.read(statusRepositoryProvider.notifier).refresh(),
                onRetryLocalStart: () => unawaited(_restartDesktopMonitor()),
              ),
              ...modeSwitchSection,
              if (isLocalMode)
                ...localServiceSection
              else ...[
                const QingyaSectionCaption('中心服务'),
                connectionCard,
                ...desktopMonitorSection,
              ],
            ],
          SettingsSection.gateway => const [
              McpGatewaySettingsSection(),
            ],
          SettingsSection.skills => const [
              SkillSettingsSection(),
            ],
          SettingsSection.notifications => [
              notificationsCard,
            ],
          SettingsSection.appearance => [
              const QingyaSectionCaption('界面外观'),
              appearanceCard,
              ...desktopIslandSection,
            ],
          SettingsSection.about => [
              aboutCard,
            ],
        };

    final listChildren = <Widget>[
      if (activeSection == null)
        ...buildHubChildren()
      else
        ...buildSectionChildren(activeSection),
    ];

    final list = QingyaSharedAxisSwitcher(
      transitionType: SharedAxisTransitionType.horizontal,
      reverse: _reverseSection,
      duration: QingyaMotion.standard,
      fillAvailableSpace: true,
      child: KeyedSubtree(
        key: ValueKey('settings-view-${activeSection?.name ?? 'hub'}'),
        child: QingyaScrollHost(
          builder: (context, scrollCtrl) => ListView(
            controller: scrollCtrl,
            physics: qingyaScrollPhysics(),
            cacheExtent: kQingyaScrollCacheExtent,
            padding: EdgeInsets.fromLTRB(
              wide ? 24 : 16,
              wide ? 18 : 14,
              wide ? 24 : 16,
              MediaQuery.paddingOf(context).bottom + 32,
            ),
            children: listChildren,
          ),
        ),
      ),
    );

    String sectionBrief(SettingsSection sec) => switch (sec) {
          SettingsSection.connection => connectionBrief,
          SettingsSection.gateway => gatewayBrief,
          SettingsSection.skills => skillsBrief,
          SettingsSection.notifications => notifyBrief,
          SettingsSection.appearance => appearanceBrief,
          SettingsSection.about => aboutBrief,
        };

    final hPad = qingyaHorizontalPadding(context);
    Widget buildSplitBody(SettingsSection selected) => Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints:
                const BoxConstraints(maxWidth: kQingyaSettingsSplitMaxWidth),
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: hPad),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    width: screenWidth >= 2100 ? 252 : 232,
                    child: QingyaScrollHost(
                      builder: (context, navCtrl) => ListView(
                        controller: navCtrl,
                        physics: qingyaScrollPhysics(),
                        padding: const EdgeInsets.fromLTRB(0, 20, 20, 32),
                        children: [
                          Padding(
                            padding: const EdgeInsets.fromLTRB(10, 0, 10, 14),
                            child: Row(
                              children: [
                                QingyaBreathingDot(
                                  color: settings.demoMode
                                      ? c.working
                                      : (snapshot.connected
                                          ? c.done
                                          : c.offline),
                                  size: 6.5,
                                  breathing: !settings.demoMode &&
                                      snapshot.connected,
                                ),
                                const SizedBox(width: 7),
                                Expanded(
                                  child: Text(
                                    settings.demoMode
                                        ? '演示模式'
                                        : (isLocalMode ? '本地单机' : '联机模式'),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: c.textSecondary,
                                    ),
                                  ),
                                ),
                                Text(
                                  versionLabel,
                                  style: qingyaMonoStyle(
                                    size: 10.5,
                                    color: c.textTertiary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const Padding(
                            padding: EdgeInsets.fromLTRB(10, 0, 10, 14),
                            child: QingyaDashedDivider(),
                          ),
                          const _DesktopSettingsNavHeader('服务与网关'),
                          _DesktopSettingsNavItem(
                            icon: Icons.dns_outlined,
                            activeIcon: Icons.dns_rounded,
                            title: '连接与服务',
                            selected: selected == SettingsSection.connection,
                            onTap: () =>
                                _openSection(SettingsSection.connection),
                          ),
                          _DesktopSettingsNavItem(
                            icon: Icons.hub_outlined,
                            activeIcon: Icons.hub_rounded,
                            title: 'MCP 网关',
                            selected: selected == SettingsSection.gateway,
                            onTap: () => _openSection(SettingsSection.gateway),
                          ),
                          _DesktopSettingsNavItem(
                            icon: Icons.auto_awesome_outlined,
                            activeIcon: Icons.auto_awesome_rounded,
                            title: '技能管理',
                            selected: selected == SettingsSection.skills,
                            onTap: () => _openSection(SettingsSection.skills),
                          ),
                          const SizedBox(height: 18),
                          const _DesktopSettingsNavHeader('通用'),
                          _DesktopSettingsNavItem(
                            icon: Icons.notifications_none_rounded,
                            activeIcon: Icons.notifications_rounded,
                            title: '通知提醒',
                            selected: selected == SettingsSection.notifications,
                            onTap: () =>
                                _openSection(SettingsSection.notifications),
                          ),
                          _DesktopSettingsNavItem(
                            icon: Icons.palette_outlined,
                            activeIcon: Icons.palette_rounded,
                            title: '外观与显示',
                            selected: selected == SettingsSection.appearance,
                            onTap: () =>
                                _openSection(SettingsSection.appearance),
                          ),
                          _DesktopSettingsNavItem(
                            icon: Icons.info_outline_rounded,
                            activeIcon: Icons.info_rounded,
                            title: '关于与更新',
                            selected: selected == SettingsSection.about,
                            badgeDot: update.isDownloading || update.isReady,
                            onTap: () => _openSection(SettingsSection.about),
                          ),
                          if (settings.demoMode) ...[
                            const Padding(
                              padding: EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 14,
                              ),
                              child: QingyaDashedDivider(),
                            ),
                            _DesktopSettingsNavItem(
                              icon: Icons.logout_rounded,
                              activeIcon: Icons.logout_rounded,
                              title: '退出演示模式',
                              selected: false,
                              accentLabel: true,
                              onTap: () async {
                                await save(settings.copyWith(demoMode: false));
                                if (context.mounted) context.go('/welcome');
                              },
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  VerticalDivider(
                    width: 1,
                    thickness: 1,
                    color: c.hairline.withValues(alpha: 0.72),
                  ),
                  Expanded(
                    child: QingyaSharedAxisSwitcher(
                      transitionType: SharedAxisTransitionType.vertical,
                      reverse: _reverseSection,
                      duration: QingyaMotion.standard,
                      fillAvailableSpace: true,
                      child: KeyedSubtree(
                        key: ValueKey('settings-split-${selected.name}'),
                        child: QingyaScrollHost(
                          builder: (context, detailCtrl) => ListView(
                            controller: detailCtrl,
                            physics: qingyaScrollPhysics(),
                            cacheExtent: kQingyaScrollCacheExtent,
                            padding: const EdgeInsets.fromLTRB(36, 22, 0, 40),
                            children: [
                              Align(
                                alignment: Alignment.topLeft,
                                child: ConstrainedBox(
                                  constraints:
                                      const BoxConstraints(maxWidth: 960),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      Text(
                                        sectionTitle(selected),
                                        style: TextStyle(
                                          fontSize: 20,
                                          fontWeight: FontWeight.w700,
                                          color: c.textPrimary,
                                          letterSpacing: -0.35,
                                        ),
                                      ),
                                      const SizedBox(height: 4),
                                      Text(
                                        sectionBrief(selected),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          color: c.textTertiary,
                                          fontFeatures: kTabularFigures,
                                        ),
                                      ),
                                      const SizedBox(height: 14),
                                      const QingyaDashedDivider(),
                                      const SizedBox(height: 18),
                                      ...buildSectionChildren(selected),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );

    final showBackButton = !splitSettings && (activeSection != null || !wide);
    final gatewayLoading = effectiveSection == SettingsSection.gateway &&
        (mcpState.loading || mcpState.busyHint != null);
    final skillsLoading = effectiveSection == SettingsSection.skills &&
        (skillState.loading || skillState.busyHint != null);

    return PopScope(
      canPop: splitSettings ||
          activeSection == null ||
          (!wide && widget.section != null),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _handleBack(wide);
      },
      child: Scaffold(
        backgroundColor: c.scaffold,
        body: Column(
          children: [
            QingyaGlassHeader(
              title: splitSettings ? '设置' : pageTitle,
              maxWidth: splitSettings ? kQingyaSettingsSplitMaxWidth : 760,
              loading: gatewayLoading || skillsLoading,
              leading: showBackButton
                  ? QingyaHeaderIconButton(
                      icon: Icons.arrow_back_ios_new_rounded,
                      tooltip: '返回',
                      onTap: () => _handleBack(wide),
                    )
                  : null,
              actions: [
                if (effectiveSection == SettingsSection.gateway && wide)
                  QingyaHeaderIconButton(
                    icon: Icons.refresh_rounded,
                    tooltip: '刷新网关配置',
                    loading: gatewayLoading,
                    onTap: () => unawaited(
                      ref
                          .read(mcpGatewayRepositoryProvider.notifier)
                          .refreshAll(),
                    ),
                  ),
                if (effectiveSection == SettingsSection.skills && wide)
                  QingyaHeaderIconButton(
                    icon: Icons.refresh_rounded,
                    tooltip: '刷新技能设置',
                    loading: skillsLoading,
                    onTap: () => unawaited(
                      ref
                          .read(skillRepositoryProvider.notifier)
                          .refreshAll(),
                    ),
                  ),
              ],
            ),
            Expanded(
              child: splitSettings && effectiveSection != null
                  ? buildSplitBody(effectiveSection)
                  : (wide
                      ? Align(
                          alignment: Alignment.topCenter,
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 760),
                            child: list,
                          ),
                        )
                      : list),
            ),
          ],
        ),
      ),
    );
  }
}

/// 桌面超大屏设置左侧无边框极简分组标题（与主侧栏视觉体系 1:1 统一）。
class _DesktopSettingsNavHeader extends StatelessWidget {
  const _DesktopSettingsNavHeader(this.title);

  final String title;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
      child: Text(
        title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: c.textTertiary,
          letterSpacing: 0.35,
        ),
      ),
    );
  }
}

/// 桌面超大屏设置左侧极简导航项：无厚重卡片外框、无高饱和色块，仅克制中性选中胶囊与细色竖标。
class _DesktopSettingsNavItem extends StatelessWidget {
  const _DesktopSettingsNavItem({
    required this.icon,
    required this.activeIcon,
    required this.title,
    required this.selected,
    required this.onTap,
    this.badgeDot = false,
    this.accentLabel = false,
  });

  final IconData icon;
  final IconData activeIcon;
  final String title;
  final bool selected;
  final VoidCallback onTap;
  final bool badgeDot;
  final bool accentLabel;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final fg = accentLabel
        ? c.primary
        : (selected ? c.textPrimary : c.textSecondary);
    final iconColor = accentLabel
        ? c.primary
        : (selected ? c.textPrimary : c.textTertiary);

    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        curve: Curves.easeOutCubic,
        decoration: BoxDecoration(
          color: selected
              ? (c.isDark ? c.surfaceSubtle : c.card)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          border: Border.all(
            color: selected
                ? (c.isDark
                    ? c.hairline.withValues(alpha: 0.9)
                    : c.hairline)
                : Colors.transparent,
            width: 0.85,
          ),
          boxShadow: selected && !c.isDark ? c.cardShadow : null,
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
            hoverColor: c.surfaceSubtle.withValues(alpha: 0.55),
            onTap: onTap,
            child: SizedBox(
              height: 38,
              child: Row(
                children: [
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 140),
                    width: 2.5,
                    height: selected ? 14 : 0,
                    margin: const EdgeInsets.only(left: 2),
                    decoration: BoxDecoration(
                      color: selected
                          ? c.primary.withValues(alpha: 0.88)
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(QingyaRadius.pill),
                    ),
                  ),
                  const SizedBox(width: 9.5),
                  Icon(
                    selected ? activeIcon : icon,
                    size: 17,
                    color: iconColor,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight:
                            selected ? FontWeight.w600 : FontWeight.w500,
                        color: fg,
                        letterSpacing: -0.1,
                      ),
                    ),
                  ),
                  if (badgeDot) ...[
                    const SizedBox(width: 8),
                    Container(
                      width: 6,
                      height: 6,
                      margin: const EdgeInsets.only(right: 10),
                      decoration: BoxDecoration(
                        color: c.primary,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ] else
                    const SizedBox(width: 10),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 手机端设置主页分组入口行：图标徽章 + 标题 + 实时配置摘要 + 右箭头。
class _SettingsHubEntryRow extends StatelessWidget {
  const _SettingsHubEntryRow({
    required this.icon,
    required this.accent,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.accentSubtitle = false,
    this.selected = false,
    this.showChevron = true,
  });

  final IconData icon;
  final Color accent;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool accentSubtitle;
  final bool selected;
  final bool showChevron;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Material(
      color: selected
          ? c.primarySoft.withValues(alpha: c.isDark ? 0.42 : 0.62)
          : Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 62),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Row(
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: accent.withValues(
                      alpha: selected
                          ? (c.isDark ? 0.24 : 0.15)
                          : (c.isDark ? 0.16 : 0.10),
                    ),
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    border: Border.all(
                      color: accent.withValues(
                        alpha: c.isDark ? 0.28 : 0.18,
                      ),
                      width: 0.7,
                    ),
                  ),
                  child: Icon(icon, size: 17.5, color: accent),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight:
                              selected ? FontWeight.w700 : FontWeight.w600,
                          color: selected ? c.primary : c.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: accentSubtitle
                              ? FontWeight.w600
                              : FontWeight.w400,
                          color: accentSubtitle ? c.primary : c.textTertiary,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                    ],
                  ),
                ),
                if (showChevron) ...[
                  const SizedBox(width: 8),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: c.textTertiary,
                  ),
                ] else if (selected) ...[
                  const SizedBox(width: 8),
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: c.primary,
                      shape: BoxShape.circle,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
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
  final ValueChanged<bool>? onChanged;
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

class _PaletteSwatchRow extends StatelessWidget {
  const _PaletteSwatchRow({
    required this.preset,
    required this.isDark,
  });

  final AppColorPreset preset;
  final bool isDark;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final p = QingyaPalette.resolve(
      isDark ? Brightness.dark : Brightness.light,
      preset,
    );
    final dots = <Color>[p.scaffold, p.primary, p.done, p.working];
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < dots.length; i++) ...[
          if (i > 0) const SizedBox(width: 4),
          Container(
            width: 9,
            height: 9,
            decoration: BoxDecoration(
              color: dots[i],
              shape: BoxShape.circle,
              border: Border.all(
                color: c.hairline,
                width: 0.8,
              ),
            ),
          ),
        ],
      ],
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
