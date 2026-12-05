import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/api/rest_client.dart';
import '../../data/desktop/desktop_monitor.dart';
import '../../data/desktop/desktop_platform.dart';
import '../../data/prefs/settings_store.dart';
import '../../data/repo/history_repository.dart';
import '../../data/repo/release_provider.dart';
import '../../data/repo/status_repository.dart';
import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/charts/token_composition_bar.dart';
import '../widgets/charts/usage_trend_chart.dart';
import '../widgets/common/brand_mark.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/empty_state.dart';
import '../widgets/session_card.dart';
import '../widgets/status_dot.dart';
import 'session_detail_page.dart';

/// 多设备运维台（v3）：
/// - 桌面宽屏：紧凑运维数据表（在线态、托管形态、版本漂移角标、今日消耗、行内快捷菜单）
/// - 顶栏：有落后版本在线设备时支持一键批量升级 + 添加设备一次性配对
/// - 手机端：紧凑设备卡片（同步透出版本漂移与快捷菜单）
class DevicesPage extends ConsumerStatefulWidget {
  const DevicesPage({super.key});

  @override
  ConsumerState<DevicesPage> createState() => _DevicesPageState();
}

class _DevicesPageState extends ConsumerState<DevicesPage> {
  bool _batchUpgrading = false;
  String? _batchHint;

  Future<void> _refresh() async {
    await ref.read(statusRepositoryProvider.notifier).refresh();
    ref.invalidate(machinesTodayUsageProvider);
    ref.invalidate(latestReleaseProvider);
  }

  void _openDevice(BuildContext context, Machine machine) {
    if (isWideLayout(context)) {
      unawaited(
        showQingyaDetailDrawer(
          context,
          title: machine.machineName,
          child: DeviceDetailPage(
            machineId: machine.machineId,
            embedded: true,
          ),
        ),
      );
    } else {
      context.push('/devices/${machine.machineId}');
    }
  }

  Future<void> _runBatchUpgrade(
    List<Machine> targets,
    ReleaseInfo latest,
  ) async {
    final settings = ref.read(settingsProvider);
    if (settings.demoMode ||
        settings.baseUrl.trim().isEmpty ||
        settings.apiKey.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('演示模式或未配置服务端，无法执行真实批量升级')),
      );
      return;
    }
    final targetTag = latest.tag.isNotEmpty ? latest.tag : latest.version;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('批量升级 ${targets.length} 台设备至 $targetTag'),
        content: Text(
          '将为以下在线设备依次下发 $targetTag 升级包（经中心服务端缓存与 SHA256 校验，升级完成后自动重启）：\n\n'
          '${targets.map((m) => '• ${m.machineName}（${m.version.isEmpty ? '未知' : m.version}）').join('\n')}',
          style: TextStyle(
            fontSize: 13,
            color: ctx.qingya.textSecondary,
            height: 1.5,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 36),
              padding: const EdgeInsets.symmetric(horizontal: 16),
            ),
            child: const Text('开始批量升级'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    final client = RestClient(
      baseUrl: settings.baseUrl,
      apiKey: settings.apiKey,
    );
    setState(() {
      _batchUpgrading = true;
      _batchHint = '正在准备批量升级…';
    });
    var okCount = 0;
    var failCount = 0;
    for (var i = 0; i < targets.length; i++) {
      final m = targets[i];
      if (!mounted) break;
      setState(
        () => _batchHint =
            '正在升级 (${i + 1}/${targets.length})：${m.machineName}…',
      );
      try {
        final cmd = await client.runMonitorCommand(
          machineId: m.machineId,
          type: 'self_update',
          payload: {'target_version': targetTag},
          timeout: const Duration(seconds: 90),
        );
        if (cmd.isSuccess) {
          okCount++;
        } else {
          failCount++;
        }
      } catch (_) {
        failCount++;
      }
    }
    if (!mounted) return;
    setState(() {
      _batchUpgrading = false;
      _batchHint = null;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('批量升级完成：成功 $okCount 台，失败 $failCount 台'),
      ),
    );
    unawaited(
      Future<void>.delayed(const Duration(seconds: 3), () {
        if (mounted) unawaited(_refresh());
      }),
    );
  }

  Future<void> _handleRowAction(
    String action,
    Machine machine,
    ReleaseInfo? latestRel,
  ) async {
    switch (action) {
      case 'detail':
        _openDevice(context, machine);
      case 'rename':
        await showRenameMachineDialog(context, ref, machine);
      case 'upgrade':
        await _runSingleMonitorOp(
          machine: machine,
          type: 'self_update',
          payload: {
            if (latestRel != null && latestRel.tag.isNotEmpty)
              'target_version': latestRel.tag,
          },
          confirmTitle: '远程升级 ${machine.machineName}',
          confirmDesc:
              '当前版本 ${machine.version.isEmpty ? '未知' : machine.version}，将拉取 ${latestRel?.tag ?? 'latest'} 并经 SHA256 校验后热更新重启。',
          okLabel: '立即升级',
          successMsg: '升级指令已完成，设备监测端正在重启',
        );
      case 'rescan':
        await _runSingleMonitorOp(
          machine: machine,
          type: 'rescan_usage',
          payload: const {},
          confirmTitle: '远程全量重扫 ${machine.machineName}',
          confirmDesc: '将清空该设备本地用量游标并重新扫描历史日志（服务端按去重键幂等入库，不重复计数）。',
          okLabel: '开始重扫',
          successMsg: '已启动全量重扫',
        );
      case 'config':
        _openDevice(context, machine);
    }
  }

  Future<void> _runSingleMonitorOp({
    required Machine machine,
    required String type,
    required Map<String, dynamic> payload,
    required String confirmTitle,
    required String confirmDesc,
    required String okLabel,
    required String successMsg,
  }) async {
    final settings = ref.read(settingsProvider);
    if (settings.demoMode ||
        settings.baseUrl.trim().isEmpty ||
        settings.apiKey.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('演示模式或未配置服务端，无法下发远程指令')),
      );
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(confirmTitle),
        content: Text(
          confirmDesc,
          style: TextStyle(fontSize: 13, color: ctx.qingya.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 36),
              padding: const EdgeInsets.symmetric(horizontal: 14),
            ),
            child: Text(okLabel),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _batchUpgrading = true;
      _batchHint = '正在向 ${machine.machineName} 下发指令…';
    });
    try {
      final client = RestClient(
        baseUrl: settings.baseUrl,
        apiKey: settings.apiKey,
      );
      final cmd = await client.runMonitorCommand(
        machineId: machine.machineId,
        type: type,
        payload: payload,
      );
      if (!mounted) return;
      if (cmd.isSuccess) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(successMsg)),
        );
        if (type == 'self_update') {
          unawaited(
            Future<void>.delayed(const Duration(seconds: 3), () {
              if (mounted) unawaited(_refresh());
            }),
          );
        }
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '执行失败：${cmd.errorMessage.isEmpty ? cmd.status : cmd.errorMessage}',
              style: TextStyle(color: context.qingya.confirm),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '指令下发失败：$e',
              style: TextStyle(color: context.qingya.confirm),
            ),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _batchUpgrading = false;
          _batchHint = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final width = MediaQuery.sizeOf(context).width;
    final wide = isWideLayout(context);
    final useTable = width >= 900;

    final status = ref.watch(statusRepositoryProvider);
    final latestRel = ref.watch(latestReleaseProvider).valueOrNull;
    final machines = [...status.machines]..sort((a, b) {
        if (a.online != b.online) return a.online ? -1 : 1;
        return a.machineName.compareTo(b.machineName);
      });
    final todayMap =
        ref.watch(machinesTodayUsageProvider).valueOrNull ?? const {};
    final maxTodayUsage = todayMap.values.fold<int>(
      1,
      (m, v) => v.realUsage > m ? v.realUsage : m,
    );

    final onlineCount = machines.where((m) => m.online).length;
    final outdatedOnline = latestRel == null
        ? const <Machine>[]
        : machines
            .where(
              (m) =>
                  m.online &&
                  isMonitorVersionOutdated(m.version, latestRel.tag),
            )
            .toList();
    final localMonRunning =
        isDesktopMonitorSupported && DesktopMonitorController.instance.state.running;

    final list = ListView(
      physics: const AlwaysScrollableScrollPhysics(
        parent: BouncingScrollPhysics(),
      ),
      padding: EdgeInsets.fromLTRB(
        wide ? 22 : 14,
        wide ? 16 : 10,
        wide ? 22 : 14,
        28,
      ),
      children: [
        PageTopBar(
          title: '设备',
          subtitle:
              '共 ${machines.length} 台节点 · $onlineCount 台在线'
              '${latestRel != null ? ' · 最新 ${latestRel.tag}' : ''}',
          connected: status.connected,
          loading: status.loading || _batchUpgrading,
          onRefresh: _refresh,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (outdatedOnline.isNotEmpty && latestRel != null && wide) ...[
                OutlinedButton.icon(
                  onPressed: _batchUpgrading
                      ? null
                      : () => _runBatchUpgrade(outdatedOnline, latestRel),
                  icon: Icon(
                    Icons.system_update_alt_rounded,
                    size: 15,
                    color: c.working,
                  ),
                  label: Text(
                    '批量升级 (${outdatedOnline.length})',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: c.textPrimary,
                    ),
                  ),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(0, 34),
                    padding: const EdgeInsets.symmetric(horizontal: 11),
                    side: BorderSide(color: c.working.withValues(alpha: 0.5)),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              FilledButton.icon(
                onPressed: () => showAddDevicePairingDialog(context, ref),
                icon: const Icon(Icons.add_rounded, size: 16),
                label: const Text('添加设备', style: TextStyle(fontSize: 12.5)),
                style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 34),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  visualDensity: VisualDensity.compact,
                ),
              ),
            ],
          ),
        ),
        if (_batchHint != null) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: c.primarySoft,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: c.primary.withValues(alpha: 0.35)),
            ),
            child: Row(
              children: [
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: c.primary,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _batchHint!,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: c.primary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 14),
        if (machines.isEmpty)
          DashboardCard(
            child: EmptyState(
              icon: Icons.dns_outlined,
              title: '还没有已接入的设备节点',
              subtitle: '点击下方按钮生成 10 分钟一次性配对命令，在 Linux 或 Windows 设备粘贴运行即可自动上线（支持内网服务端转发安装包）',
              action: FilledButton.icon(
                onPressed: () => showAddDevicePairingDialog(context, ref),
                icon: const Icon(Icons.add_link_rounded, size: 16),
                label: const Text('生成一次性配对命令'),
                style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 38),
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                ),
              ),
            ),
          )
        else if (useTable)
          // 桌面高密度运维表格
          Container(
            decoration: BoxDecoration(
              color: c.card,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: c.border),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(
                  height: 36,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  decoration: BoxDecoration(
                    color: c.surfaceSubtle,
                    border: Border(bottom: BorderSide(color: c.border)),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        flex: 4,
                        child: Text(
                          '节点与平台',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: c.textTertiary,
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 94,
                        child: Text(
                          '托管形态',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: c.textTertiary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 158,
                        child: Text(
                          '版本与更新',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: c.textTertiary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 86,
                        child: Text(
                          '活跃会话',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: c.textTertiary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 150,
                        child: Text(
                          '今日消耗',
                          textAlign: TextAlign.right,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: c.textTertiary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      SizedBox(
                        width: 78,
                        child: Text(
                          '心跳',
                          textAlign: TextAlign.right,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: c.textTertiary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 44),
                    ],
                  ),
                ),
                for (var i = 0; i < machines.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: c.divider),
                  _DeviceFleetRow(
                    machine: machines[i],
                    sessions: status.sessionsFor(machines[i].machineId),
                    todayMetrics: todayMap[machines[i].machineName] ??
                        todayMap[machines[i].machineId],
                    maxTodayUsage: maxTodayUsage,
                    latestTag: latestRel?.tag,
                    isOutdated: latestRel != null &&
                        machines[i].online &&
                        isMonitorVersionOutdated(
                          machines[i].version,
                          latestRel.tag,
                        ),
                    isLocalDesktopManaged:
                        localMonRunning && i == 0 && machines[i].online,
                    onTap: () => _openDevice(context, machines[i]),
                    onAction: (act) =>
                        _handleRowAction(act, machines[i], latestRel),
                  ),
                ],
              ],
            ),
          )
        else
          Column(
            children: [
              for (var i = 0; i < machines.length; i++) ...[
                if (i > 0) const SizedBox(height: 10),
                _DeviceCard(
                  machine: machines[i],
                  sessions: status.sessionsFor(machines[i].machineId),
                  todayMetrics: todayMap[machines[i].machineName] ??
                      todayMap[machines[i].machineId],
                  maxTodayUsage: maxTodayUsage,
                  latestTag: latestRel?.tag,
                  isOutdated: latestRel != null &&
                      machines[i].online &&
                      isMonitorVersionOutdated(
                        machines[i].version,
                        latestRel.tag,
                      ),
                  onTap: () => _openDevice(context, machines[i]),
                  onRename: () =>
                      showRenameMachineDialog(context, ref, machines[i]),
                ),
              ],
            ],
          ),
      ],
    );

    final body = wide
        ? Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1400),
              child: list,
            ),
          )
        : RefreshIndicator(
            color: c.primary,
            onRefresh: _refresh,
            child: list,
          );

    return Scaffold(
      backgroundColor: c.scaffold,
      body: SafeArea(bottom: false, child: body),
    );
  }
}

class _DeviceFleetRow extends StatelessWidget {
  const _DeviceFleetRow({
    required this.machine,
    required this.sessions,
    required this.todayMetrics,
    required this.maxTodayUsage,
    required this.latestTag,
    required this.isOutdated,
    required this.isLocalDesktopManaged,
    required this.onTap,
    required this.onAction,
  });

  final Machine machine;
  final List<Session> sessions;
  final UsageMetrics? todayMetrics;
  final int maxTodayUsage;
  final String? latestTag;
  final bool isOutdated;
  final bool isLocalDesktopManaged;
  final VoidCallback onTap;
  final ValueChanged<String> onAction;

  IconData get _platformIcon {
    final p = machine.platform.toLowerCase();
    if (p.contains('darwin') || p.contains('mac')) return Icons.laptop_mac_rounded;
    if (p.contains('win')) return Icons.desktop_windows_rounded;
    if (p.contains('linux')) return Icons.dns_rounded;
    return Icons.devices_other_rounded;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final active = sessions.where((s) => s.state.isActive).toList();
    final confirmCount =
        active.where((s) => s.state == SessionState.confirm).length;
    final workingCount =
        active.where((s) => s.state == SessionState.working).length;
    final todayUsage = todayMetrics?.realUsage ?? 0;
    final usageRatio = maxTodayUsage > 0
        ? (todayUsage / maxTodayUsage).clamp(0.0, 1.0)
        : 0.0;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        hoverColor: c.surfaceHover.withValues(alpha: 0.55),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            children: [
              // 节点名 + 平台
              Expanded(
                flex: 4,
                child: Row(
                  children: [
                    OnlineDot(online: machine.online, size: 8),
                    const SizedBox(width: 10),
                    Container(
                      width: 30,
                      height: 30,
                      decoration: BoxDecoration(
                        color: c.surfaceSubtle,
                        borderRadius: BorderRadius.circular(7),
                        border: Border.all(color: c.border),
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        _platformIcon,
                        size: 15,
                        color: machine.online ? c.textPrimary : c.textTertiary,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            machine.machineName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: c.textPrimary,
                            ),
                          ),
                          Text(
                            '${platformDisplayName(machine.platform)} · ${machine.machineId}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              fontFamily: 'monospace',
                              color: c.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              // 托管形态
              SizedBox(
                width: 94,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2.5,
                    ),
                    decoration: BoxDecoration(
                      color: isLocalDesktopManaged
                          ? c.primarySoft
                          : c.surfaceSubtle,
                      borderRadius: BorderRadius.circular(5),
                      border: Border.all(
                        color: isLocalDesktopManaged
                            ? c.primary.withValues(alpha: 0.35)
                            : c.border,
                      ),
                    ),
                    child: Text(
                      isLocalDesktopManaged ? '本机内置' : '独立监测',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: isLocalDesktopManaged
                            ? c.primary
                            : c.textSecondary,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              // 版本 + 漂移角标
              SizedBox(
                width: 158,
                child: Row(
                  children: [
                    Text(
                      machine.version.isEmpty ? '—' : machine.version,
                      style: TextStyle(
                        fontSize: 12,
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.w600,
                        color: c.textSecondary,
                      ),
                    ),
                    if (isOutdated && latestTag != null) ...[
                      const SizedBox(width: 6),
                      InkWell(
                        borderRadius: BorderRadius.circular(5),
                        onTap: () => onAction('upgrade'),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 5.5,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: c.workingSoft,
                            borderRadius: BorderRadius.circular(5),
                            border: Border.all(
                              color: c.working.withValues(alpha: 0.4),
                            ),
                          ),
                          child: Text(
                            '升 $latestTag',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              color: c.working,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              // 活跃会话
              SizedBox(
                width: 86,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: _DeviceBadge(
                    label: active.isEmpty ? '无活跃' : '${active.length} 活跃',
                    color: confirmCount > 0
                        ? c.confirm
                        : (workingCount > 0 ? c.working : c.textTertiary),
                    bg: confirmCount > 0
                        ? c.confirmSoft
                        : (workingCount > 0 ? c.workingSoft : c.surfaceSubtle),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              // 今日消耗 + 占比条
              SizedBox(
                width: 150,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      todayUsage > 0
                          ? '${formatTokens(todayUsage)} · ${formatUsd(todayMetrics?.estimatedCostUsd, priced: todayMetrics?.priced ?? false)}'
                          : '—',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: todayUsage > 0 ? c.textPrimary : c.textTertiary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                    const SizedBox(height: 4),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(999),
                      child: LinearProgressIndicator(
                        value: todayUsage > 0 ? math.max(0.05, usageRatio) : 0,
                        minHeight: 3,
                        backgroundColor: c.surfaceSubtle,
                        valueColor: AlwaysStoppedAnimation<Color>(c.primary),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              // 心跳
              SizedBox(
                width: 78,
                child: Text(
                  formatRelativeTime(machine.lastSeenAt, empty: '未知'),
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              // 行内快捷运维菜单
              PopupMenuButton<String>(
                tooltip: '快捷运维操作',
                onSelected: onAction,
                itemBuilder: (_) => [
                  const PopupMenuItem(
                    value: 'detail',
                    height: 36,
                    child: Text('查看详情与配置', style: TextStyle(fontSize: 12.5)),
                  ),
                  PopupMenuItem(
                    value: 'upgrade',
                    enabled: machine.online,
                    height: 36,
                    child: Text(
                      latestTag != null ? '远程升级 ($latestTag)' : '远程升级',
                      style: const TextStyle(fontSize: 12.5),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'rescan',
                    enabled: machine.online,
                    height: 36,
                    child: const Text('远程全量重扫',
                        style: TextStyle(fontSize: 12.5)),
                  ),
                  const PopupMenuDivider(),
                  const PopupMenuItem(
                    value: 'rename',
                    height: 36,
                    child: Text('重命名设备', style: TextStyle(fontSize: 12.5)),
                  ),
                ],
                child: Container(
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                    color: c.surfaceSubtle,
                    borderRadius: BorderRadius.circular(7),
                    border: Border.all(color: c.border),
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    Icons.more_horiz_rounded,
                    size: 16,
                    color: c.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DeviceCard extends StatelessWidget {
  const _DeviceCard({
    required this.machine,
    required this.sessions,
    required this.todayMetrics,
    required this.maxTodayUsage,
    required this.latestTag,
    required this.isOutdated,
    required this.onTap,
    required this.onRename,
  });

  final Machine machine;
  final List<Session> sessions;
  final UsageMetrics? todayMetrics;
  final int maxTodayUsage;
  final String? latestTag;
  final bool isOutdated;
  final VoidCallback onTap;
  final VoidCallback onRename;

  IconData get _platformIcon {
    final p = machine.platform.toLowerCase();
    if (p.contains('darwin') || p.contains('mac')) return Icons.laptop_mac_rounded;
    if (p.contains('win')) return Icons.desktop_windows_rounded;
    if (p.contains('linux')) return Icons.dns_rounded;
    return Icons.devices_other_rounded;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final active = sessions.where((s) => s.state.isActive).toList();
    final confirmCount =
        active.where((s) => s.state == SessionState.confirm).length;
    final workingCount =
        active.where((s) => s.state == SessionState.working).length;
    final todayUsage = todayMetrics?.realUsage ?? 0;
    final usageRatio = maxTodayUsage > 0
        ? (todayUsage / maxTodayUsage).clamp(0.0, 1.0)
        : 0.0;

    return Material(
      color: c.card,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        hoverColor: c.surfaceHover.withValues(alpha: 0.4),
        onTap: onTap,
        onLongPress: onRename,
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: confirmCount > 0
                  ? c.confirm.withValues(alpha: 0.45)
                  : c.border,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: c.surfaceSubtle,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: c.border),
                    ),
                    alignment: Alignment.center,
                    child: Icon(
                      _platformIcon,
                      size: 17,
                      color: machine.online ? c.primary : c.textTertiary,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                machine.machineName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w700,
                                  color: c.textPrimary,
                                ),
                              ),
                            ),
                            if (isOutdated && latestTag != null)
                              Container(
                                margin: const EdgeInsets.only(right: 4),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: c.workingSoft,
                                  borderRadius: BorderRadius.circular(5),
                                ),
                                child: Text(
                                  '可升级 $latestTag',
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    color: c.working,
                                  ),
                                ),
                              ),
                            InkWell(
                              borderRadius: BorderRadius.circular(6),
                              onTap: onRename,
                              child: Padding(
                                padding: const EdgeInsets.all(4),
                                child: Icon(
                                  Icons.edit_outlined,
                                  size: 14,
                                  color: c.textTertiary,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 3),
                        Row(
                          children: [
                            OnlineDot(online: machine.online, size: 7),
                            const SizedBox(width: 5),
                            Text(
                              machine.online ? '在线' : '离线',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: machine.online ? c.online : c.offline,
                              ),
                            ),
                            Flexible(
                              child: Text(
                                ' · ${platformDisplayName(machine.platform)}'
                                '${machine.version.isNotEmpty ? ' · ${machine.version}' : ''}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: c.textSecondary,
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  _DeviceBadge(
                    label: active.isEmpty ? '无活跃会话' : '${active.length} 个活跃',
                    color: confirmCount > 0
                        ? c.confirm
                        : (workingCount > 0 ? c.working : c.textSecondary),
                    bg: confirmCount > 0
                        ? c.confirmSoft
                        : (workingCount > 0
                            ? c.workingSoft
                            : c.surfaceSubtle),
                  ),
                  const Spacer(),
                  Text(
                    '心跳 ${formatRelativeTime(machine.lastSeenAt, empty: '未知')}',
                    style: TextStyle(
                      fontSize: 11,
                      color: c.textTertiary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 9),
              Row(
                children: [
                  Text(
                    '今日消耗',
                    style: TextStyle(fontSize: 11, color: c.textTertiary),
                  ),
                  const Spacer(),
                  Text(
                    todayUsage > 0
                        ? '${formatTokens(todayUsage)} · ${formatUsd(todayMetrics?.estimatedCostUsd, priced: todayMetrics?.priced ?? false)}'
                        : '暂无消耗',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: todayUsage > 0 ? c.textPrimary : c.textTertiary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 5),
              ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: LinearProgressIndicator(
                  value: todayUsage > 0 ? math.max(0.04, usageRatio) : 0,
                  minHeight: 3.5,
                  backgroundColor: c.surfaceSubtle,
                  valueColor: AlwaysStoppedAnimation<Color>(c.primary),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DeviceBadge extends StatelessWidget {
  const _DeviceBadge({
    required this.label,
    required this.color,
    required this.bg,
  });

  final String label;
  final Color color;
  final Color bg;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: color,
          fontFeatures: kTabularFigures,
        ),
      ),
    );
  }
}

/// 设备详情页（手机端全屏 / 桌面端叠层抽屉嵌入）。
class DeviceDetailPage extends ConsumerStatefulWidget {
  const DeviceDetailPage({
    super.key,
    required this.machineId,
    this.embedded = false,
  });

  final String machineId;
  final bool embedded;

  @override
  ConsumerState<DeviceDetailPage> createState() => _DeviceDetailPageState();
}

class _DeviceDetailPageState extends ConsumerState<DeviceDetailPage> {
  bool _showIdle = false;
  bool _remoteBusy = false;
  String? _remoteHint;

  RestClient? _restClient() {
    final settings = ref.read(settingsProvider);
    if (settings.demoMode ||
        settings.baseUrl.trim().isEmpty ||
        settings.apiKey.trim().isEmpty) {
      return null;
    }
    return RestClient(baseUrl: settings.baseUrl, apiKey: settings.apiKey);
  }

  void _showSnack(String msg, {bool isError = false}) {
    if (!mounted) return;
    final c = context.qingya;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          msg,
          style: isError ? TextStyle(color: c.confirm) : null,
        ),
      ),
    );
  }

  Future<void> _handleRemoteUpgrade(Machine? machine) async {
    final client = _restClient();
    if (client == null) {
      _showSnack('演示模式或未配置服务，无法下发远程升级', isError: true);
      return;
    }
    setState(() {
      _remoteBusy = true;
      _remoteHint = '正在检查服务端最新版本…';
    });
    try {
      final latest = await client.fetchLatestRelease();
      if (!mounted) return;
      final currentVer = (machine?.version ?? '').trim();
      final targetTag = latest.tag.isNotEmpty ? latest.tag : latest.version;
      final confirm = await showDialog<bool>(
        context: context,
        builder: (ctx) {
          final colors = ctx.qingya;
          return AlertDialog(
            title: const Text('远程升级监测端'),
            content: Text(
              '当前版本：${currentVer.isEmpty ? '未知' : currentVer}\n'
              '目标版本：$targetTag\n\n'
              '安装包将由中心服务端缓存并经 SHA256 校验后转发到目标设备，升级后自动重启。',
              style: TextStyle(
                fontSize: 13,
                color: colors.textSecondary,
                height: 1.5,
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(true),
                style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 38),
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                ),
                child: const Text('立即升级'),
              ),
            ],
          );
        },
      );
      if (confirm != true || !mounted) return;

      setState(() => _remoteHint = '正在向设备下发 $targetTag 升级包…');
      final cmd = await client.runMonitorCommand(
        machineId: widget.machineId,
        type: 'self_update',
        payload: {'target_version': targetTag},
        timeout: const Duration(seconds: 120),
      );
      if (!mounted) return;
      if (cmd.isSuccess) {
        _showSnack('升级成功（$targetTag），设备监测端正在重启');
        unawaited(
          Future<void>.delayed(const Duration(seconds: 3), () {
            if (mounted) {
              unawaited(ref.read(statusRepositoryProvider.notifier).refresh());
            }
          }),
        );
      } else {
        _showSnack(
          '升级失败：${cmd.errorMessage.isEmpty ? cmd.status : cmd.errorMessage}',
          isError: true,
        );
      }
    } catch (e) {
      _showSnack('远程升级失败：$e', isError: true);
    } finally {
      if (mounted) {
        setState(() {
          _remoteBusy = false;
          _remoteHint = null;
        });
      }
    }
  }

  Future<void> _handleRemoteConfig(Machine? machine) async {
    final client = _restClient();
    if (client == null) {
      _showSnack('演示模式或未配置服务，无法调整远程采集配置', isError: true);
      return;
    }
    setState(() {
      _remoteBusy = true;
      _remoteHint = '正在读取设备当前采集配置…';
    });
    try {
      final getCmd = await client.runMonitorCommand(
        machineId: widget.machineId,
        type: 'get_usage_config',
        timeout: const Duration(seconds: 30),
      );
      if (!mounted) return;
      if (!getCmd.isSuccess || getCmd.resultMap == null) {
        _showSnack(
          '读取采集配置失败：${getCmd.errorMessage.isEmpty ? getCmd.status : getCmd.errorMessage}',
          isError: true,
        );
        return;
      }
      final current = MonitorUsageConfig.fromJson(getCmd.resultMap!);
      setState(() {
        _remoteBusy = false;
        _remoteHint = null;
      });
      final editResult = await showDialog<_RemoteUsageConfigDraft>(
        context: context,
        builder: (ctx) => _RemoteUsageConfigDialog(
          machineName: machine?.machineName ?? widget.machineId,
          initial: current,
        ),
      );
      if (editResult == null || !mounted) return;

      setState(() {
        _remoteBusy = true;
        _remoteHint = '正在下发新的采集配置…';
      });
      final updateCmd = await client.runMonitorCommand(
        machineId: widget.machineId,
        type: 'update_usage_config',
        payload: {
          'usage_disabled_agents': editResult.disabledAgents,
          if (current.os == 'windows') 'usage_wsl_mode': editResult.wslMode,
          if (editResult.resetCursors) 'reset_cursors': true,
        },
        timeout: const Duration(seconds: 60),
      );
      if (!mounted) return;
      if (updateCmd.isSuccess) {
        _showSnack('采集配置已生效并写入远程 monitor.json');
      } else {
        _showSnack(
          '更新配置失败：${updateCmd.errorMessage.isEmpty ? updateCmd.status : updateCmd.errorMessage}',
          isError: true,
        );
      }
    } catch (e) {
      _showSnack('远程配置失败：$e', isError: true);
    } finally {
      if (mounted) {
        setState(() {
          _remoteBusy = false;
          _remoteHint = null;
        });
      }
    }
  }

  Future<void> _handleRemoteStatusConfig(Machine? machine) async {
    final client = _restClient();
    if (client == null) {
      _showSnack('演示模式或未配置服务，无法调整状态接入配置', isError: true);
      return;
    }
    setState(() {
      _remoteBusy = true;
      _remoteHint = '正在读取设备状态监控与 Hook/插件接入状态…';
    });
    try {
      final getCmd = await client.runMonitorCommand(
        machineId: widget.machineId,
        type: 'get_status_config',
        timeout: const Duration(seconds: 30),
      );
      if (!mounted) return;
      if (!getCmd.isSuccess || getCmd.resultMap == null) {
        _showSnack(
          '读取状态接入配置失败：${getCmd.errorMessage.isEmpty ? getCmd.status : getCmd.errorMessage}',
          isError: true,
        );
        return;
      }
      final current = MonitorStatusConfig.fromJson(getCmd.resultMap!);
      setState(() {
        _remoteBusy = false;
        _remoteHint = null;
      });
      final draft = await showDialog<_RemoteStatusConfigDraft>(
        context: context,
        builder: (ctx) => _RemoteStatusConfigDialog(
          machineName: machine?.machineName ?? widget.machineId,
          initial: current,
        ),
      );
      if (draft == null || !mounted) return;

      setState(() {
        _remoteBusy = true;
        _remoteHint = '正在下发状态监控与 Hook/插件配置…';
      });
      final setupCmd = await client.runMonitorCommand(
        machineId: widget.machineId,
        type: 'setup_status_hooks',
        payload: {
          'status_disabled_agents': draft.disabledAgents,
          'status_modes': draft.statusModes,
          'clear_status_modes': true,
          if (draft.installAll) 'install_all': true,
          if (draft.installAgents.isNotEmpty)
            'install_agents': draft.installAgents,
          if (draft.uninstallAgents.isNotEmpty)
            'uninstall_agents': draft.uninstallAgents,
        },
        timeout: const Duration(seconds: 60),
      );
      if (!mounted) return;
      if (setupCmd.isSuccess) {
        final after = setupCmd.resultMap != null
            ? MonitorStatusConfig.fromJson(setupCmd.resultMap!)
            : null;
        final okCount =
            after?.results.where((r) => r.ok && r.action != 'skip').length ?? 0;
        final failCount = after?.results.where((r) => !r.ok).length ?? 0;
        if (failCount > 0) {
          final firstErr = after!.results.firstWhere((r) => !r.ok);
          _showSnack(
            '状态配置已保存（成功 $okCount 项，失败 $failCount 项：${firstErr.agent} ${firstErr.message}）',
            isError: true,
          );
        } else if (okCount > 0) {
          _showSnack('状态接入配置已生效（已更新 $okCount 个代理的 Hook/插件）');
        } else {
          _showSnack('状态监控配置已生效并写入远程 monitor.json');
        }
      } else {
        _showSnack(
          '下发状态接入配置失败：${setupCmd.errorMessage.isEmpty ? setupCmd.status : setupCmd.errorMessage}',
          isError: true,
        );
      }
    } catch (e) {
      _showSnack('状态接入配置失败：$e', isError: true);
    } finally {
      if (mounted) {
        setState(() {
          _remoteBusy = false;
          _remoteHint = null;
        });
      }
    }
  }

  Future<void> _handleRemoteRescan() async {
    final client = _restClient();
    if (client == null) {
      _showSnack('演示模式或未配置服务，无法触发远程重扫', isError: true);
      return;
    }
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final colors = ctx.qingya;
        return AlertDialog(
          title: const Text('远程全量重扫用量'),
          content: Text(
            '将清空该设备本地游标并重新扫描全部启用代理的历史日志（服务端按去重键幂等入库，不会重复计数）。确认继续？',
            style: TextStyle(
              fontSize: 13,
              color: colors.textSecondary,
              height: 1.5,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              style: FilledButton.styleFrom(
                minimumSize: const Size(0, 38),
                padding: const EdgeInsets.symmetric(horizontal: 16),
              ),
              child: const Text('开始重扫'),
            ),
          ],
        );
      },
    );
    if (confirm != true || !mounted) return;

    setState(() {
      _remoteBusy = true;
      _remoteHint = '正在重置游标并启动全量扫描…';
    });
    try {
      final cmd = await client.runMonitorCommand(
        machineId: widget.machineId,
        type: 'rescan_usage',
        timeout: const Duration(seconds: 60),
      );
      if (!mounted) return;
      if (cmd.isSuccess) {
        final files = cmd.resultMap?['files_discovered'];
        _showSnack(
          files != null
              ? '已启动全量重扫（发现 $files 个日志文件）'
              : '已启动全量重扫，稍后自动汇总入库',
        );
      } else {
        _showSnack(
          '重扫失败：${cmd.errorMessage.isEmpty ? cmd.status : cmd.errorMessage}',
          isError: true,
        );
      }
    } catch (e) {
      _showSnack('远程重扫失败：$e', isError: true);
    } finally {
      if (mounted) {
        setState(() {
          _remoteBusy = false;
          _remoteHint = null;
        });
      }
    }
  }

  void _openSession(BuildContext context, Session s) {
    if (widget.embedded) {
      unawaited(
        showQingyaDetailDrawer(
          context,
          title: s.title,
          child: SessionDetailPage(
            machineId: s.machineId,
            agent: s.agent,
            sessionId: s.sessionId,
            embedded: true,
          ),
        ),
      );
    } else {
      context.push(
        '/devices/${s.machineId}/sessions/${s.agent}/${Uri.encodeComponent(s.sessionId)}',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final status = ref.watch(statusRepositoryProvider);
    final latestRel = ref.watch(latestReleaseProvider).valueOrNull;
    final deviceUsageAsync = ref.watch(deviceUsageProvider(widget.machineId));

    Machine? machine;
    for (final item in status.machines) {
      if (item.machineId == widget.machineId) {
        machine = item;
        break;
      }
    }
    final all = status.sessionsFor(widget.machineId);
    final active = all.where((s) => s.state.isActive).toList();
    final idle = all.where((s) => !s.state.isActive).toList();

    final title = machine?.machineName ?? widget.machineId;
    final online = machine?.online == true;
    final isOutdated = latestRel != null &&
        machine != null &&
        online &&
        isMonitorVersionOutdated(machine.version, latestRel.tag);
    final deviceUsage = deviceUsageAsync.valueOrNull;

    final weekGroups = deviceUsage?.weekTrend.groups ?? const [];
    final sparkLabels = <String>[
      for (final g in weekGroups)
        g.key.length >= 10 ? g.key.substring(5, 10) : g.key,
    ];
    final sparkValues = <double>[
      for (final g in weekGroups) g.metrics.realUsage.toDouble(),
    ];
    final agentUsageCounts = <String, int>{
      for (final g
          in deviceUsage?.byAgent.groups ?? const <UsageBreakdownGroup>[])
        g.key: g.metrics.realUsage,
    };

    return Scaffold(
      backgroundColor: c.scaffold,
      body: SafeArea(
        child: Column(
          children: [
            // 顶部导航条
            Container(
              padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
              decoration: BoxDecoration(
                color: c.card,
                border: Border(bottom: BorderSide(color: c.border)),
              ),
              child: Row(
                children: [
                  if (!widget.embedded)
                    IconButton(
                      onPressed: () => context.pop(),
                      visualDensity: VisualDensity.compact,
                      icon: Icon(
                        Icons.arrow_back_ios_new_rounded,
                        size: 17,
                        color: c.textPrimary,
                      ),
                    )
                  else
                    const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                            color: c.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Row(
                          children: [
                            OnlineDot(online: online, size: 7),
                            const SizedBox(width: 5),
                            Text(
                              online ? '在线' : '离线',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: online ? c.online : c.offline,
                              ),
                            ),
                            Flexible(
                              child: Text(
                                ' · ${platformDisplayName(machine?.platform)}'
                                '${(machine?.version ?? '').isNotEmpty ? ' · ${machine!.version}' : ''}'
                                ' · 心跳 ${formatRelativeTime(machine?.lastSeenAt, empty: '未知')}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: c.textTertiary,
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  if (machine != null)
                    IconButton(
                      tooltip: '重命名设备',
                      onPressed: () =>
                          showRenameMachineDialog(context, ref, machine!),
                      visualDensity: VisualDensity.compact,
                      icon: Icon(
                        Icons.edit_outlined,
                        size: 17,
                        color: c.textSecondary,
                      ),
                    ),
                  if (widget.embedded)
                    IconButton(
                      tooltip: '关闭',
                      onPressed: () {
                        final stack = QingyaDrawerStack.maybeOf(context);
                        if (stack != null) {
                          stack.closeAll();
                        } else {
                          Navigator.of(context).pop();
                        }
                      },
                      visualDensity: VisualDensity.compact,
                      icon: Icon(
                        Icons.close_rounded,
                        size: 18,
                        color: c.textSecondary,
                      ),
                    ),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                physics: const BouncingScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 28),
                children: [
                  // 监测端远程运维卡片
                  DashboardCard(
                    title: '监测端远程管理',
                    subtitle: _remoteHint ??
                        (online
                            ? (isOutdated
                                ? '当前 ${machine.version} · 发现新版本 ${latestRel.tag} 可升级'
                                : '当前版本 ${(machine?.version ?? '').isNotEmpty ? machine!.version : '未知'} · 支持热更新与配置下发')
                            : '设备离线，上线后可下发远程操作'),
                    padding: const EdgeInsets.all(14),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilledButton.tonalIcon(
                          onPressed: (!online || _remoteBusy)
                              ? null
                              : () => _handleRemoteUpgrade(machine),
                          icon: const Icon(
                            Icons.system_update_alt_rounded,
                            size: 16,
                          ),
                          label: Text(
                            isOutdated ? '升级至 ${latestRel.tag}' : '远程升级',
                            style: const TextStyle(fontSize: 12.5),
                          ),
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(0, 36),
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                          ),
                        ),
                        OutlinedButton.icon(
                          onPressed: (!online || _remoteBusy)
                              ? null
                              : () => _handleRemoteConfig(machine),
                          icon: const Icon(Icons.tune_rounded, size: 16),
                          label: const Text(
                            '采集配置',
                            style: TextStyle(fontSize: 12.5),
                          ),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(0, 36),
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                          ),
                        ),
                        OutlinedButton.icon(
                          onPressed: (!online || _remoteBusy)
                              ? null
                              : () => _handleRemoteStatusConfig(machine),
                          icon: const Icon(Icons.hub_outlined, size: 16),
                          label: const Text(
                            '状态接入',
                            style: TextStyle(fontSize: 12.5),
                          ),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(0, 36),
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                          ),
                        ),
                        OutlinedButton.icon(
                          onPressed: (!online || _remoteBusy)
                              ? null
                              : _handleRemoteRescan,
                          icon: const Icon(Icons.refresh_rounded, size: 16),
                          label: const Text(
                            '全量重扫',
                            style: TextStyle(fontSize: 12.5),
                          ),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(0, 36),
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  // 近 7 天趋势 + 代理占比
                  DashboardCard(
                    title: '近期消耗趋势',
                    subtitle: deviceUsage == null
                        ? '加载本机统计中…'
                        : '今日 ${formatTokens(deviceUsage.today.metrics.realUsage, empty: '0')} · '
                            '${formatUsd(deviceUsage.today.metrics.estimatedCostUsd, priced: deviceUsage.today.metrics.priced)}',
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        MiniTrendChart(
                          labels: sparkLabels,
                          values: sparkValues,
                          valueFormatter: (v) =>
                              formatTokens(v.round(), empty: '0'),
                          height: 114,
                        ),
                        const SizedBox(height: 12),
                        Divider(height: 1, color: c.divider),
                        const SizedBox(height: 10),
                        Text(
                          '近 7 天代理消耗占比',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: c.textSecondary,
                          ),
                        ),
                        const SizedBox(height: 8),
                        AgentShareBar(
                          counts: agentUsageCounts,
                          valueFormatter: (n) => formatTokens(n, empty: '0'),
                          emptyText: '近 7 天暂无本机消耗',
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                  Text(
                    '活跃会话（${active.length}）',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: c.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 8),
                  if (active.isEmpty)
                    DashboardCard(
                      padding: const EdgeInsets.all(14),
                      child: Center(
                        child: Text(
                          '该设备当前没有活跃会话',
                          style: TextStyle(
                            fontSize: 12,
                            color: c.textTertiary,
                          ),
                        ),
                      ),
                    )
                  else
                    for (var i = 0; i < active.length; i++) ...[
                      if (i > 0) const SizedBox(height: 8),
                      SessionCard(
                        session: active[i],
                        compact: true,
                        onTap: () => _openSession(context, active[i]),
                      ),
                    ],
                  if (idle.isNotEmpty) ...[
                    const SizedBox(height: 14),
                    InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => setState(() => _showIdle = !_showIdle),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Row(
                          children: [
                            Text(
                              '空闲会话（${idle.length}）',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                                color: c.textSecondary,
                              ),
                            ),
                            const Spacer(),
                            Icon(
                              _showIdle
                                  ? Icons.expand_less_rounded
                                  : Icons.expand_more_rounded,
                              size: 18,
                              color: c.textTertiary,
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (_showIdle) ...[
                      const SizedBox(height: 8),
                      for (var i = 0; i < idle.length; i++) ...[
                        if (i > 0) const SizedBox(height: 8),
                        SessionCard(
                          session: idle[i],
                          compact: true,
                          onTap: () => _openSession(context, idle[i]),
                        ),
                      ],
                    ],
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String platformLabel(String? platform) => platformDisplayName(platform);

Future<void> showRenameMachineDialog(
  BuildContext context,
  WidgetRef ref,
  Machine machine,
) async {
  final controller = TextEditingController(text: machine.machineName);
  final name = await showDialog<String>(
    context: context,
    builder: (ctx) {
      final colors = ctx.qingya;
      return AlertDialog(
        title: const Text('给设备起个名字'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 40,
          style: TextStyle(fontSize: 14, color: colors.textPrimary),
          cursorColor: colors.primary,
          decoration: const InputDecoration(
            hintText: '例如：书房主机 / 生产节点 01',
            counterText: '',
          ),
          onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            style: TextButton.styleFrom(foregroundColor: colors.textSecondary),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 38),
              padding: const EdgeInsets.symmetric(horizontal: 18),
            ),
            child: const Text('保存'),
          ),
        ],
      );
    },
  );
  controller.dispose();
  if (name == null || name.isEmpty || name == machine.machineName) return;
  try {
    await ref
        .read(statusRepositoryProvider.notifier)
        .renameMachine(machine.machineId, name);
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已改名为「$name」')),
      );
    }
  } catch (e) {
    if (context.mounted) {
      final c = context.qingya;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('改名失败：$e', style: TextStyle(color: c.confirm)),
        ),
      );
    }
  }
}

/// 打开「添加新设备」一次性配对弹窗（支持全局 Ctrl+K 命令面板与设备页共同调用）。
Future<void> showAddDevicePairingDialog(
  BuildContext context,
  WidgetRef ref,
) async {
  await showDialog<void>(
    context: context,
    builder: (ctx) => const _AddDevicePairingDialog(),
  );
}

enum _PairingOsTab { linux, windows }

class _AddDevicePairingDialog extends ConsumerStatefulWidget {
  const _AddDevicePairingDialog();

  @override
  ConsumerState<_AddDevicePairingDialog> createState() =>
      _AddDevicePairingDialogState();
}

class _AddDevicePairingDialogState
    extends ConsumerState<_AddDevicePairingDialog> {
  _PairingOsTab _tab = _PairingOsTab.linux;
  bool _loading = true;
  String? _error;
  PairingTokenInfo? _info;
  Timer? _countdownTimer;
  int _remainingSec = 0;
  late final Set<String> _initialOnlineIds;
  Machine? _detectedNewMachine;

  @override
  void initState() {
    super.initState();
    _initialOnlineIds = {
      for (final m in ref.read(statusRepositoryProvider).machines)
        if (m.online) m.machineId,
    };
    unawaited(_generate());
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    super.dispose();
  }

  Future<void> _generate() async {
    _countdownTimer?.cancel();
    setState(() {
      _loading = true;
      _error = null;
      _detectedNewMachine = null;
    });
    final settings = ref.read(settingsProvider);
    if (settings.demoMode) {
      final exp = DateTime.now().add(const Duration(minutes: 10));
      setState(() {
        _loading = false;
        _info = PairingTokenInfo(
          token: 'pt_demo_preview_token',
          expiresAt: exp,
          ttlSeconds: 600,
          serverUrl: 'https://status.example.com',
          linuxCmd:
              "curl -fsSL 'https://status.example.com/api/v1/install.sh' | bash -s -- --server 'https://status.example.com' --pair-token 'pt_demo_preview_token' --from-server",
          windowsCmd:
              "\$s='https://status.example.com'; irm \"\$s/api/v1/install.ps1\" -OutFile \"\$env:TEMP\\as-install.ps1\"; & \"\$env:TEMP\\as-install.ps1\" -Server \$s -PairToken 'pt_demo_preview_token' -FromServer",
        );
        _remainingSec = 600;
      });
      _startTimer(exp);
      return;
    }
    if (settings.baseUrl.trim().isEmpty || settings.apiKey.trim().isEmpty) {
      setState(() {
        _loading = false;
        _error = '请先在设置页配置服务地址和访问密钥';
      });
      return;
    }
    try {
      final client = RestClient(
        baseUrl: settings.baseUrl,
        apiKey: settings.apiKey,
      );
      final info = await client.createPairingToken(ttlSeconds: 600);
      if (!mounted) return;
      final exp = info.expiresAt ??
          DateTime.now().add(Duration(seconds: info.ttlSeconds));
      setState(() {
        _loading = false;
        _info = info;
        _remainingSec = exp.difference(DateTime.now()).inSeconds.clamp(0, 3600);
      });
      _startTimer(exp);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '生成配对码失败：$e';
      });
    }
  }

  void _startTimer(DateTime expiresAt) {
    _countdownTimer?.cancel();
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final left = expiresAt.difference(DateTime.now()).inSeconds;
      if (left <= 0) {
        _countdownTimer?.cancel();
        setState(() => _remainingSec = 0);
      } else {
        setState(() => _remainingSec = left);
      }
    });
  }

  String _formatCountdown(int sec) {
    final m = (sec ~/ 60).toString().padLeft(2, '0');
    final s = (sec % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final machines = ref.watch(statusRepositoryProvider).machines;
    if (_detectedNewMachine == null) {
      for (final m in machines) {
        if (m.online && !_initialOnlineIds.contains(m.machineId)) {
          _detectedNewMachine = m;
          break;
        }
      }
    }

    final cmdText = _info == null
        ? ''
        : (_tab == _PairingOsTab.linux ? _info!.linuxCmd : _info!.windowsCmd);
    final expired = _info != null && _remainingSec <= 0;

    return AlertDialog(
      title: Row(
        children: [
          const Expanded(child: Text('添加新设备')),
          if (_detectedNewMachine != null)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: c.doneSoft,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                '已接入',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: c.done,
                ),
              ),
            )
          else if (_info != null)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: expired ? c.confirmSoft : c.primarySoft,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                expired ? '已过期' : '有效 ${_formatCountdown(_remainingSec)}',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: expired ? c.confirm : c.primary,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ),
        ],
      ),
      content: SizedBox(
        width: 540,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_detectedNewMachine != null) ...[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: c.doneSoft,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: c.done.withValues(alpha: 0.4)),
                ),
                child: Row(
                  children: [
                    Icon(Icons.check_circle_rounded, size: 18, color: c.done),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Text(
                        '已检测到新设备「${_detectedNewMachine!.machineName}」成功上线！',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
            ],
            Text(
              '在目标电脑或服务器上执行下面的一行命令即可自动安装并配对。命令仅含 10 分钟一次性令牌，绝不暴露主密钥，安装包由中心服务端缓存转发（适配内网无代理环境）。',
              style: TextStyle(
                fontSize: 12.5,
                color: c.textSecondary,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerLeft,
              child: SegmentedToggle<_PairingOsTab>(
                value: _tab,
                options: const [
                  (_PairingOsTab.linux, 'Linux 服务器'),
                  (_PairingOsTab.windows, 'Windows PowerShell'),
                ],
                onChanged: (v) => setState(() => _tab = v),
              ),
            ),
            const SizedBox(height: 12),
            if (_loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 28),
                child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
              )
            else if (_error != null)
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: c.confirmSoft,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  _error!,
                  style: TextStyle(fontSize: 12.5, color: c.confirm),
                ),
              )
            else
              CodeSnippetBox(
                code: cmdText,
                copySuccessMessage: '已复制配对命令（10 分钟内有效，不含明文密钥）',
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _loading ? null : _generate,
          child: const Text('重新生成'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          style: TextButton.styleFrom(foregroundColor: c.textSecondary),
          child: const Text('关闭'),
        ),
        FilledButton.icon(
          onPressed: (_loading || cmdText.isEmpty || expired)
              ? null
              : () async {
                  await Clipboard.setData(ClipboardData(text: cmdText));
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('已复制配对命令（10 分钟内有效，不含明文密钥）'),
                      ),
                    );
                  }
                },
          icon: const Icon(Icons.copy_rounded, size: 15),
          label: const Text('复制命令'),
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 38),
            padding: const EdgeInsets.symmetric(horizontal: 16),
          ),
        ),
      ],
    );
  }
}

class _RemoteUsageConfigDraft {
  const _RemoteUsageConfigDraft({
    required this.disabledAgents,
    required this.wslMode,
    required this.resetCursors,
  });

  final List<String> disabledAgents;
  final String wslMode;
  final bool resetCursors;
}

class _RemoteUsageConfigDialog extends StatefulWidget {
  const _RemoteUsageConfigDialog({
    required this.machineName,
    required this.initial,
  });

  final String machineName;
  final MonitorUsageConfig initial;

  @override
  State<_RemoteUsageConfigDialog> createState() =>
      _RemoteUsageConfigDialogState();
}

class _RemoteUsageConfigDialogState extends State<_RemoteUsageConfigDialog> {
  late final Set<String> _disabled;
  late String _wslMode;
  bool _resetCursors = false;

  static const _wslModes = <(String, String)>[
    ('both', '本机 + WSL 双向'),
    ('native-only', '仅 Windows 本机'),
    ('wsl-only', '仅 WSL Linux'),
    ('wsl-first', 'WSL 优先'),
    ('native-first', '本机优先'),
  ];

  @override
  void initState() {
    super.initState();
    _disabled = {...widget.initial.usageDisabledAgents};
    _wslMode = widget.initial.usageWslMode.isEmpty
        ? 'both'
        : widget.initial.usageWslMode;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final slugs = knownUsageAgentSlugs;
    final isWindows = widget.initial.os == 'windows';

    return AlertDialog(
      title: Text('远程采集配置 · ${widget.machineName}'),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '取消勾选后，监测端将停止扫描对应代理渠道的本地日志。',
                style: TextStyle(fontSize: 12, color: c.textSecondary),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final slug in slugs)
                    FilterChip(
                      label: Text(
                        agentDisplayName(slug),
                        style: const TextStyle(fontSize: 12),
                      ),
                      selected: !_disabled.contains(slug),
                      onSelected: (enabled) {
                        setState(() {
                          if (enabled) {
                            _disabled.remove(slug);
                          } else {
                            _disabled.add(slug);
                          }
                        });
                      },
                    ),
                ],
              ),
              if (isWindows) ...[
                const SizedBox(height: 14),
                Text(
                  'Windows WSL 扫描模式',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(height: 6),
                InputDecorator(
                  decoration: const InputDecoration(
                    isDense: true,
                    contentPadding:
                        EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      isExpanded: true,
                      isDense: true,
                      value: _wslModes.any((e) => e.$1 == _wslMode)
                          ? _wslMode
                          : 'both',
                      items: [
                        for (final (val, label) in _wslModes)
                          DropdownMenuItem(value: val, child: Text(label)),
                      ],
                      onChanged: (v) {
                        if (v != null) setState(() => _wslMode = v);
                      },
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 10),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: const Text(
                  '保存后立即清空游标并全量重扫',
                  style: TextStyle(fontSize: 12.5),
                ),
                value: _resetCursors,
                onChanged: (v) => setState(() => _resetCursors = v == true),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          style: TextButton.styleFrom(foregroundColor: c.textSecondary),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () {
            final list = _disabled.toList()..sort();
            Navigator.of(context).pop(
              _RemoteUsageConfigDraft(
                disabledAgents: list,
                wslMode: _wslMode,
                resetCursors: _resetCursors,
              ),
            );
          },
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 38),
            padding: const EdgeInsets.symmetric(horizontal: 16),
          ),
          child: const Text('保存并下发'),
        ),
      ],
    );
  }
}

class _RemoteStatusConfigDraft {
  const _RemoteStatusConfigDraft({
    required this.disabledAgents,
    required this.statusModes,
    required this.installAgents,
    required this.uninstallAgents,
    required this.installAll,
  });

  final List<String> disabledAgents;
  final Map<String, String> statusModes;
  final List<String> installAgents;
  final List<String> uninstallAgents;
  final bool installAll;
}

class _RemoteStatusConfigDialog extends StatefulWidget {
  const _RemoteStatusConfigDialog({
    required this.machineName,
    required this.initial,
  });

  final String machineName;
  final MonitorStatusConfig initial;

  @override
  State<_RemoteStatusConfigDialog> createState() =>
      _RemoteStatusConfigDialogState();
}

class _RemoteStatusConfigDialogState extends State<_RemoteStatusConfigDialog> {
  late final Map<String, String> _modes;
  late final Set<String> _installSet;
  late final Set<String> _uninstallSet;
  bool _onlyInstalled = true;
  bool _installAll = false;

  static const _modeOptions = <(String, String)>[
    ('auto', '自动'),
    ('hook', '仅 Hook/插件'),
    ('file', '仅文件'),
    ('off', '关闭'),
  ];

  @override
  void initState() {
    super.initState();
    _modes = {};
    for (final a in widget.initial.agents) {
      _modes[a.agent] = a.disabled ? 'off' : (a.mode.isEmpty ? 'auto' : a.mode);
    }
    _installSet = {};
    _uninstallSet = {};
    final anyInstalled = widget.initial.agents.any((a) => a.installed);
    _onlyInstalled = anyInstalled;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final visibleAgents = widget.initial.agents
        .where((a) => !_onlyInstalled || a.installed || a.hookInstalled)
        .toList();

    return AlertDialog(
      title: Text('多代理状态接入 · ${widget.machineName}'),
      content: SizedBox(
        width: 600,
        height: 460,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '独立于用量采集配置：可按代理切换监控模式，并为支持 Hook/插件的代理一键安装或卸载（写入前自动备份原配置）。',
              style: TextStyle(fontSize: 12, color: c.textSecondary, height: 1.4),
            ),
            if (widget.initial.markersDir.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                '本地信号目录：${widget.initial.markersDir}',
                style: TextStyle(fontSize: 11, color: c.textTertiary),
              ),
            ],
            const SizedBox(height: 10),
            Row(
              children: [
                FilterChip(
                  label: Text(
                    '仅看已检测到 (${widget.initial.agents.where((a) => a.installed || a.hookInstalled).length})',
                    style: const TextStyle(fontSize: 12),
                  ),
                  selected: _onlyInstalled,
                  onSelected: (v) => setState(() => _onlyInstalled = v),
                ),
                const SizedBox(width: 8),
                FilterChip(
                  label: const Text(
                    '一键接入全部已检测代理',
                    style: TextStyle(fontSize: 12),
                  ),
                  selected: _installAll,
                  onSelected: (v) => setState(() => _installAll = v),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Expanded(
              child: ListView.separated(
                itemCount: visibleAgents.length,
                separatorBuilder: (_, __) => Divider(height: 1, color: c.divider),
                itemBuilder: (ctx, idx) {
                  final a = visibleAgents[idx];
                  final curMode = _modes[a.agent] ?? 'auto';
                  final wantInstall = _installSet.contains(a.agent);
                  final wantUninstall = _uninstallSet.contains(a.agent);

                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  AgentBadge(agent: a.agent, compact: true),
                                  Text(
                                    a.installed ? '已探测' : '未探测',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: a.installed
                                          ? c.done
                                          : c.textTertiary,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  if (a.supportsHook)
                                    Text(
                                      a.hookInstalled ? '· 已接入' : '· 未接入',
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: a.hookInstalled
                                            ? c.primary
                                            : c.textSecondary,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    )
                                  else
                                    Text(
                                      '· 只读自动',
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: c.textTertiary,
                                      ),
                                    ),
                                  for (final cap in a.capabilities)
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 5,
                                        vertical: 1.5,
                                      ),
                                      decoration: BoxDecoration(
                                        color: c.surfaceSubtle,
                                        borderRadius: BorderRadius.circular(4),
                                      ),
                                      child: Text(
                                        cap,
                                        style: TextStyle(
                                          fontSize: 10,
                                          color: c.textSecondary,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                              if (a.note.isNotEmpty) ...[
                                const SizedBox(height: 3),
                                Text(
                                  a.note,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: c.textTertiary,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        SizedBox(
                          width: 98,
                          child: DropdownButtonHideUnderline(
                            child: DropdownButton<String>(
                              isExpanded: true,
                              isDense: true,
                              value: _modeOptions.any((e) => e.$1 == curMode)
                                  ? curMode
                                  : 'auto',
                              style: TextStyle(
                                fontSize: 12,
                                color: c.textPrimary,
                              ),
                              items: [
                                for (final (val, label) in _modeOptions)
                                  DropdownMenuItem(
                                    value: val,
                                    child: Text(label),
                                  ),
                              ],
                              onChanged: (v) {
                                if (v != null) {
                                  setState(() => _modes[a.agent] = v);
                                }
                              },
                            ),
                          ),
                        ),
                        if (a.supportsHook) ...[
                          const SizedBox(width: 6),
                          if (!a.hookInstalled)
                            ActionChip(
                              visualDensity: VisualDensity.compact,
                              label: Text(
                                wantInstall ? '待安装' : '接入',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: wantInstall
                                      ? c.primary
                                      : c.textPrimary,
                                ),
                              ),
                              onPressed: () {
                                setState(() {
                                  if (wantInstall) {
                                    _installSet.remove(a.agent);
                                  } else {
                                    _installSet.add(a.agent);
                                    _uninstallSet.remove(a.agent);
                                  }
                                });
                              },
                            )
                          else
                            ActionChip(
                              visualDensity: VisualDensity.compact,
                              label: Text(
                                wantUninstall ? '待卸载' : '卸载',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: wantUninstall
                                      ? c.confirm
                                      : c.textSecondary,
                                ),
                              ),
                              onPressed: () {
                                setState(() {
                                  if (wantUninstall) {
                                    _uninstallSet.remove(a.agent);
                                  } else {
                                    _uninstallSet.add(a.agent);
                                    _installSet.remove(a.agent);
                                  }
                                });
                              },
                            ),
                        ],
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          style: TextButton.styleFrom(foregroundColor: c.textSecondary),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () {
            final disabled = <String>[];
            final modesOut = <String, String>{};
            _modes.forEach((agent, mode) {
              if (mode == 'off') {
                disabled.add(agent);
              } else if (mode != 'auto') {
                modesOut[agent] = mode;
              }
            });
            disabled.sort();
            Navigator.of(context).pop(
              _RemoteStatusConfigDraft(
                disabledAgents: disabled,
                statusModes: modesOut,
                installAgents: _installSet.toList()..sort(),
                uninstallAgents: _uninstallSet.toList()..sort(),
                installAll: _installAll,
              ),
            );
          },
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 38),
            padding: const EdgeInsets.symmetric(horizontal: 16),
          ),
          child: const Text('保存并下发'),
        ),
      ],
    );
  }
}
