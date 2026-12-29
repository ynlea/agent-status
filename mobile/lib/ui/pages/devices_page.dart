import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/api/rest_client.dart';
import '../../data/desktop/desktop_monitor.dart';
import '../../data/prefs/active_connection.dart';
import '../../data/prefs/settings_store.dart';
import '../../data/repo/history_repository.dart';
import '../../data/repo/release_provider.dart';
import '../../data/repo/server_info_provider.dart';
import '../../data/repo/status_repository.dart';
import '../../data/repo/upgrade_repository.dart';
import '../../data/repo/usage_repository.dart';
import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/charts/device_activity_strip.dart';
import '../widgets/charts/token_composition_bar.dart';
import '../widgets/charts/usage_trend_chart.dart';
import '../widgets/common/brand_mark.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/liquid_nav_bar.dart';
import '../widgets/common/skeleton.dart';
import '../widgets/common/smooth_scroll.dart';
import '../widgets/empty_state.dart';
import '../widgets/mcp/mcp_common_widgets.dart';
import '../widgets/mcp/mcp_linkage_cards.dart';
import '../widgets/quota_section.dart';
import '../widgets/session_card.dart';
import '../widgets/skills/skill_common_widgets.dart';
import '../widgets/status_dot.dart';
import '../widgets/upgrade_progress_card.dart';
import '../widgets/workspace/workspace_navigation.dart';
import 'session_detail_page.dart';

enum _DeviceQuickFilter { all, online, active }

/// 设备管理页：
/// - 宽屏（>=1040）：无框轻芽机群脉搏栏 + 清爽虚线分隔仪表列表
/// - 手机/窄窗：轻芽顶部语义细线卡片 + 行内菜单 + 快捷工作区跳转
class DevicesPage extends ConsumerStatefulWidget {
  const DevicesPage({super.key});

  @override
  ConsumerState<DevicesPage> createState() => _DevicesPageState();
}

class _DevicesPageState extends ConsumerState<DevicesPage> {
  final _scrollCtrl = QingyaScrollController();
  _DeviceQuickFilter _filter = _DeviceQuickFilter.all;
  bool _opBusy = false;
  String? _opHint;

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _confirmServerUpgrade(
    BuildContext context,
    String targetTag,
  ) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('远程升级中心服务端'),
        content: Text(
          targetTag.isNotEmpty
              ? '服务端将下载并校验 $targetTag，自检通过后自动重启（预计短暂中断约 5 秒）。旧版本会保留为 .bak 备份。'
              : '服务端将下载并校验最新发行包，自检通过后自动重启（预计短暂中断约 5 秒）。旧版本会保留为 .bak 备份。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('开始升级'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await ref.read(serverInfoProvider.notifier).triggerUpgrade(
          targetVersion: targetTag.isNotEmpty ? targetTag : null,
        );
  }

  Future<void> _refresh() async {
    final isLocalMode = ref.read(activeConnectionProvider).isLocalMode;
    await Future.wait([
      ref.read(statusRepositoryProvider.notifier).refresh(),
      ref.read(todayOverviewUsageProvider.notifier).refresh(),
      if (!isLocalMode)
        ref.read(upgradeRepositoryProvider.notifier).syncFromServer(),
      if (!isLocalMode)
        ref.read(serverInfoProvider.notifier).refresh(silent: true),
    ]);
    ref.invalidate(machinesTodayUsageProvider);
    if (!isLocalMode) {
      ref.invalidate(latestReleaseProvider);
    }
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
      context.push('/device/${Uri.encodeComponent(machine.machineId)}');
    }
  }

  Future<void> _runBatchUpgrade(
    List<Machine> targets,
    ReleaseInfo latest,
  ) async {
    final conn = ref.read(activeConnectionProvider);
    if (!conn.canRequestApi || conn.isLocalMode) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('当前无法执行远程升级')),
      );
      return;
    }
    final targetTag = latest.tag.isNotEmpty ? latest.tag : latest.version;
    final drainWarning = mcpUpgradeDrainWarningText(targets);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('升级 ${targets.length} 台设备至 $targetTag'),
        content: Text(
          '将由后端托管分步升级（下载 → 预检 → 替换重启 → 上线确认），离开页面不会中断：\n\n'
          '${targets.map((m) => '· ${m.machineName}').join('\n')}$drainWarning',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('开始升级'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    try {
      final res = await ref
          .read(upgradeRepositoryProvider.notifier)
          .startBatchUpgrade(targets: targets, latest: latest);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(res.buildFeedbackMessage())),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('提交批量升级失败：$e')),
      );
    }
  }

  Future<void> _startHostedSingleUpgrade({
    required Machine machine,
    required String targetVersion,
    required String sha256,
    required String confirmTitle,
    required String confirmDesc,
    required String okLabel,
  }) async {
    final conn = ref.read(activeConnectionProvider);
    if (!conn.canRequestApi || conn.isLocalMode) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('当前无法执行远程升级')),
      );
      return;
    }
    final drainWarning = mcpUpgradeDrainWarningText([machine]);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(confirmTitle),
        content: Text('$confirmDesc$drainWarning'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(okLabel),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    try {
      await ref.read(upgradeRepositoryProvider.notifier).startSingleUpgrade(
            machine: machine,
            targetVersion: targetVersion,
            sha256: sha256,
          );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('${machine.machineName} 升级已交由后端执行，可实时查看各步进度'),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('启动升级失败：$e')),
      );
    }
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
      case 'delete':
        await showDeleteMachineDialog(context, ref, machine);
      case 'upgrade':
        if (latestRel != null) {
          final eval = evaluateMonitorUpgrade(machine, latestRel);
          if (!eval.needsUpgrade) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  eval.hasDigestVerified
                      ? '${machine.machineName} 已是最新版本（${eval.targetTag}，校验一致），无需更新'
                      : '${machine.machineName} 已是最新版本（${eval.targetTag}），无需更新',
                ),
              ),
            );
            return;
          }
          final desc = switch (eval.status) {
            MonitorUpgradeStatus.digestMismatch =>
              '版本号同为 ${eval.targetTag}，但程序校验和不一致（本机 ${eval.shortLocalSha} / 官方 ${eval.shortRemoteSha}）。升级由后端托管并带自检与失败回滚，是否覆盖同步？',
            MonitorUpgradeStatus.devOrUnknown =>
              '当前版本为 ${eval.currentVersion.isEmpty ? '未知' : eval.currentVersion}，将更新至正式版 ${eval.targetTag}（带替换前自检与失败自动回滚）。',
            _ =>
              '将从 ${eval.currentVersion} 更新至 ${eval.targetTag}（后端托管进度，带替换前自检与失败自动回滚）。',
          };
          await _startHostedSingleUpgrade(
            machine: machine,
            targetVersion: eval.targetTag,
            sha256: eval.remoteSha256,
            confirmTitle: eval.status == MonitorUpgradeStatus.digestMismatch
                ? '同步官方构建 · ${machine.machineName}'
                : '升级 ${machine.machineName}',
            confirmDesc: desc,
            okLabel: eval.status == MonitorUpgradeStatus.digestMismatch
                ? '覆盖同步'
                : '立即升级',
          );
          return;
        }
        await _startHostedSingleUpgrade(
          machine: machine,
          targetVersion: '',
          sha256: '',
          confirmTitle: '升级 ${machine.machineName}',
          confirmDesc: '将更新至最新版本（后端托管进度，带替换前自检与失败自动回滚）。',
          okLabel: '立即升级',
        );
      case 'rescan':
        await _runSingleMonitorOp(
          machine: machine,
          type: 'rescan_usage',
          payload: const {},
          confirmTitle: '重新扫描 ${machine.machineName}',
          confirmDesc: '将重新扫描该设备的历史用量日志，不会产生重复记录。',
          okLabel: '开始扫描',
          successMsg: '已开始重新扫描',
        );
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
    final conn = ref.read(activeConnectionProvider);
    if (!conn.canRequestApi) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(conn.isLocalMode ? '本机服务尚未就绪' : '当前无法发送远程指令'),
        ),
      );
      return;
    }
    final drainWarning = type == 'self_update'
        ? mcpUpgradeDrainWarningText([machine])
        : '';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(confirmTitle),
        content: Text('$confirmDesc$drainWarning'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(okLabel),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _opBusy = true;
      _opHint = '正在处理 ${machine.machineName}…';
    });
    try {
      final client = RestClient(
        baseUrl: conn.baseUrl,
        apiKey: conn.apiKey,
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
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '操作失败：${cmd.errorMessage.isEmpty ? cmd.status : cmd.errorMessage}',
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('操作失败：$e')),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _opBusy = false;
          _opHint = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ShellFreezeConsumer(builder: _buildContent);
  }

  Widget _buildContent(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final width = MediaQuery.sizeOf(context).width;
    final wide = isWideLayout(context);
    final useTable = width >= 1040;

    final conn = ref.watch(activeConnectionProvider);
    final status = ref.watch(statusRepositoryProvider);
    final upgradeState = ref.watch(upgradeRepositoryProvider);
    final latestRel =
        conn.isLocalMode ? null : ref.watch(latestReleaseProvider).valueOrNull;

    if (conn.isLocalMode) {
      Machine? localMachine;
      final localId = conn.localMachineId.trim();
      if (localId.isNotEmpty) {
        for (final m in status.machines) {
          if (m.machineId == localId) {
            localMachine = m;
            break;
          }
        }
      }
      localMachine ??= status.machines.firstOrNull;
      if (localMachine != null) {
        return DeviceDetailPage(
          machineId: localMachine.machineId,
          singleMachineMode: true,
        );
      }

      final hPad = qingyaHorizontalPadding(context);
      final localError = (conn.error ?? '').trim();
      final waitingList = ListView(
        controller: _scrollCtrl,
        physics: qingyaScrollPhysics(alwaysScrollable: true),
        padding: EdgeInsets.fromLTRB(
          hPad,
          16,
          hPad,
          wide ? 32 : kFloatingDockClearance,
        ),
        children: [
          QingyaDisconnectBanner(
            connected: status.connected,
            error: status.error,
            connection: conn,
            onRetry: _refresh,
          ),
          DashboardCard(
            child: localError.isNotEmpty
                ? EmptyState(
                    icon: Icons.error_outline_rounded,
                    title: '本机服务启动失败',
                    subtitle: localError,
                    action: FilledButton.icon(
                      onPressed: () =>
                          unawaited(DesktopMonitorController.instance.restart()),
                      icon: const Icon(Icons.restart_alt_rounded, size: 17),
                      label: const Text('重试启动'),
                    ),
                  )
                : Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 34,
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          width: 24,
                          height: 24,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.4,
                            color: c.primary,
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          conn.isStarting
                              ? '正在启动本机服务…'
                              : '正在等待本机首次心跳…',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          conn.isStarting
                              ? '本机服务就绪后会自动展示会话、用量、状态接入与采集设置'
                              : '本机服务已就绪，首次心跳到达后会自动展示本机详情',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 13,
                            color: c.textSecondary,
                            height: 1.5,
                          ),
                        ),
                        if (!conn.isStarting) ...[
                          const SizedBox(height: 16),
                          OutlinedButton.icon(
                            onPressed: _refresh,
                            icon: const Icon(Icons.refresh_rounded, size: 16),
                            label: const Text('立即刷新'),
                          ),
                        ],
                      ],
                    ),
                  ),
          ),
        ],
      );

      final waitingBody = wide
          ? Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: kQingyaFluidMaxWidth),
                child: waitingList,
              ),
            )
          : QingyaRefreshIndicator(onRefresh: _refresh, child: waitingList);

      return Scaffold(
        backgroundColor: c.scaffold,
        body: Column(
          children: [
            QingyaGlassHeader(
              title: '本机',
              showMobileSettings: true,
              actions: [
                if (wide)
                  QingyaHeaderIconButton(
                    icon: Icons.refresh_rounded,
                    tooltip: '刷新',
                    loading: status.loading || conn.isStarting,
                    onTap: _refresh,
                  ),
              ],
            ),
            Expanded(child: waitingBody),
          ],
        ),
      );
    }
    final machines = [...status.machines]..sort((a, b) {
        if (a.online != b.online) return a.online ? -1 : 1;
        return a.machineName.compareTo(b.machineName);
      });
    final machineNames = <String, String>{
      for (final m in machines) m.machineId: m.machineName,
    };
    final visibleUpgrades = upgradeState.visibleCommands;
    final todayMap =
        ref.watch(machinesTodayUsageProvider).valueOrNull ?? const {};
    final hourly12Map =
        ref.watch(todayOverviewUsageProvider).valueOrNull?.machineHourly12 ??
            const <String, List<int>>{};
    final maxTodayUsage = todayMap.values.fold<int>(
      1,
      (m, v) => v.realUsage > m ? v.realUsage : m,
    );

    final onlineCount = machines.where((m) => m.online).length;
    var fleetActiveSessions = 0;
    var fleetConfirmCount = 0;
    var fleetTodayUsage = 0;
    var fleetTodayCost = 0.0;
    var fleetPriced = false;
    var gatewayRunningCount = 0;
    for (final m in machines) {
      final active = status
          .sessionsFor(m.machineId)
          .where((s) => s.state.isActive);
      for (final s in active) {
        fleetActiveSessions++;
        if (s.state == SessionState.confirm) fleetConfirmCount++;
      }
      final tm = todayMap[m.machineName] ?? todayMap[m.machineId];
      if (tm != null) {
        fleetTodayUsage += tm.realUsage;
        if (tm.priced && tm.estimatedCostUsd != null) {
          fleetPriced = true;
          fleetTodayCost += tm.estimatedCostUsd!;
        }
      }
      if (m.online && m.mcpGateway?.state == 'running') {
        gatewayRunningCount++;
      }
    }

    final effectiveFilter =
        machines.length < 2 ? _DeviceQuickFilter.all : _filter;
    final visibleMachines = switch (effectiveFilter) {
      _DeviceQuickFilter.all => machines,
      _DeviceQuickFilter.online => machines.where((m) => m.online).toList(),
      _DeviceQuickFilter.active => machines
          .where(
            (m) => status
                .sessionsFor(m.machineId)
                .any((s) => s.state.isActive),
          )
          .toList(),
    };

    final outdatedOnline = latestRel == null
        ? const <Machine>[]
        : machines
            .where(
              (m) =>
                  isMachineUpgradeAvailable(m, latestRel) &&
                  upgradeState.forMachine(m.machineId)?.isActive != true,
            )
            .toList();
    final newerOnlineCount = latestRel == null
        ? 0
        : outdatedOnline
            .where(
              (m) =>
                  evaluateMonitorUpgrade(m, latestRel).status !=
                  MonitorUpgradeStatus.digestMismatch,
            )
            .length;
    final digestMismatchCount = outdatedOnline.length - newerOnlineCount;
    final serverInfoState = conn.isLocalMode ? null : ref.watch(serverInfoProvider);

    final hPad = qingyaHorizontalPadding(context);
    final bottomPad = wide ? 32.0 : kFloatingDockClearance;
    final listContent = LayoutBuilder(
      builder: (context, constraints) {
        final contentWidth = (constraints.maxWidth - hPad * 2)
            .clamp(0.0, kQingyaFluidMaxWidth);
        final showActivityCol = contentWidth >= 820;
        final ultraTable = contentWidth >= 1400;

        return CustomScrollView(
          controller: _scrollCtrl,
          physics: qingyaScrollPhysics(alwaysScrollable: true),
          cacheExtent: kQingyaScrollCacheExtent,
          slivers: [
            SliverPadding(
              padding: EdgeInsets.fromLTRB(hPad, 16, hPad, 0),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    QingyaDisconnectBanner(
                      connected: status.connected,
                      error: status.error,
                      connection: conn,
                      onRetry: _refresh,
                    ),
                    if (_opHint != null) ...[
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 11,
                        ),
                        decoration: BoxDecoration(
                          color: c.primarySoft,
                          borderRadius: BorderRadius.circular(QingyaRadius.md),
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
                                _opHint!,
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w500,
                                  color: c.primary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 14),
                    ],
                    if (visibleUpgrades.isNotEmpty) ...[
                      UpgradeFleetBanner(
                        commands: visibleUpgrades,
                        machineNames: machineNames,
                        onDismissOne: (id) => ref
                            .read(upgradeRepositoryProvider.notifier)
                            .dismissCommand(id),
                        onDismissFinished: () => ref
                            .read(upgradeRepositoryProvider.notifier)
                            .dismissFinished(),
                        onTapMachine: (mid) {
                          for (final m in machines) {
                            if (m.machineId == mid) {
                              _openDevice(context, m);
                              break;
                            }
                          }
                        },
                      ),
                      const SizedBox(height: 14),
                    ],
                    if (outdatedOnline.isNotEmpty && latestRel != null) ...[
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: c.workingSoft,
                          borderRadius: BorderRadius.circular(QingyaRadius.md),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.system_update_alt_rounded,
                              size: 16,
                              color: c.working,
                            ),
                            const SizedBox(width: 9),
                            Expanded(
                              child: Text(
                                newerOnlineCount > 0 && digestMismatchCount > 0
                                    ? '$newerOnlineCount 台设备可更新至 ${latestRel.tag} · $digestMismatchCount 台构建摘要不同'
                                    : (newerOnlineCount > 0
                                        ? '$newerOnlineCount 台设备可更新至 ${latestRel.tag}'
                                        : '$digestMismatchCount 台设备本地构建与官方 ${latestRel.tag} 摘要不同'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w500,
                                  color: c.working,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            TextButton(
                              onPressed: () =>
                                  _runBatchUpgrade(outdatedOnline, latestRel),
                              style: TextButton.styleFrom(
                                foregroundColor: c.working,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 6,
                                ),
                                minimumSize: const Size(0, 32),
                              ),
                              child: Text(
                                newerOnlineCount > 0 ? '一键升级' : '同步官方包',
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 14),
                    ],
                    if (serverInfoState?.info != null && !conn.isLocalMode) ...[
                      _ServerOverviewCard(
                        connection: conn,
                        state: serverInfoState!,
                        latestRel: latestRel,
                        onUpgrade: (targetTag) => unawaited(
                          _confirmServerUpgrade(context, targetTag),
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],
                    if (wide && !(status.loading && machines.isEmpty) && machines.isNotEmpty) ...[
                      _DeviceFleetPulseBar(
                        totalMachines: machines.length,
                        onlineCount: onlineCount,
                        activeSessions: fleetActiveSessions,
                        confirmCount: fleetConfirmCount,
                        todayUsage: fleetTodayUsage,
                        todayCost: fleetTodayCost,
                        priced: fleetPriced,
                        gatewayRunningCount: gatewayRunningCount,
                        filter: effectiveFilter,
                        onFilterChanged: (next) =>
                            setState(() => _filter = next),
                      ),
                      const SizedBox(height: 12),
                    ],
                    if (!wide && !useTable && !(status.loading && machines.isEmpty) && machines.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(2, 0, 2, 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                if (onlineCount > 0 && fleetActiveSessions > 0)
                                  QingyaBreathingDot(
                                    color: fleetConfirmCount > 0
                                        ? c.confirm
                                        : c.done,
                                    size: 7,
                                    breathing: true,
                                  )
                                else
                                  OnlineDot(
                                    online: onlineCount > 0,
                                    size: 7,
                                  ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    '在线 $onlineCount / ${machines.length} 台',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w500,
                                      fontFeatures: kTabularFigures,
                                      color: c.textSecondary,
                                    ),
                                  ),
                                ),
                                if (fleetTodayUsage > 0)
                                  Text(
                                    '今日 ${formatTokens(fleetTodayUsage, empty: '0')}',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w500,
                                      fontFeatures: kTabularFigures,
                                      color: c.textTertiary,
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                children: [
                                  _MobileWorkspaceJumpPill(
                                    icon: Icons.grid_view_outlined,
                                    label: '代理装配 ›',
                                    onTap: () => navigateToAgents(context, ref),
                                  ),
                                  const SizedBox(width: 6),
                                  _MobileWorkspaceJumpPill(
                                    icon: Icons.folder_outlined,
                                    label: '项目覆写 ›',
                                    onTap: () =>
                                        navigateToProjects(context, ref),
                                  ),
                                  const SizedBox(width: 6),
                                  _MobileWorkspaceJumpPill(
                                    icon: Icons.hub_outlined,
                                    label: 'MCP 网关 ›',
                                    onTap: () =>
                                        navigateToMcpGateway(context, ref),
                                  ),
                                  const SizedBox(width: 6),
                                  _MobileWorkspaceJumpPill(
                                    icon: Icons.auto_awesome_outlined,
                                    label: 'SKILL 库 ›',
                                    onTap: () => navigateToSkills(context, ref),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
            if (status.loading && machines.isEmpty)
              SliverPadding(
                padding: EdgeInsets.fromLTRB(hPad, 0, hPad, bottomPad),
                sliver: SliverToBoxAdapter(
                  child: KeyedSubtree(
                    key: ValueKey('devices-skeleton-$useTable'),
                    child: QingyaDevicesSkeleton(useTable: useTable),
                  ),
                ),
              )
            else if (machines.isEmpty)
              SliverPadding(
                padding: EdgeInsets.fromLTRB(hPad, 0, hPad, bottomPad),
                sliver: SliverToBoxAdapter(
                  child: KeyedSubtree(
                    key: const ValueKey('devices-empty'),
                    child: DashboardCard(
                      child: EmptyState(
                        icon: Icons.dns_outlined,
                        title: '还没有已接入的设备',
                        subtitle: '生成配对命令并在目标电脑运行即可接入',
                        action: FilledButton.icon(
                          onPressed: () =>
                              showAddDevicePairingDialog(context, ref),
                          icon: const Icon(Icons.add_link_rounded, size: 17),
                          label: const Text('添加设备'),
                        ),
                      ),
                    ),
                  ),
                ),
              )
            else if (visibleMachines.isEmpty)
              SliverPadding(
                padding: EdgeInsets.fromLTRB(hPad, 0, hPad, bottomPad),
                sliver: SliverToBoxAdapter(
                  child: DashboardCard(
                    child: EmptyState(
                      compact: true,
                      icon: Icons.filter_list_off_rounded,
                      title: '当前筛选下暂无设备',
                      subtitle: useTable ? '切换回全部设备以查看完整机群' : null,
                      action: TextButton(
                        onPressed: () =>
                            setState(() => _filter = _DeviceQuickFilter.all),
                        child: const Text('显示全部设备'),
                      ),
                    ),
                  ),
                ),
              )
            else if (useTable)
              SliverPadding(
                padding: EdgeInsets.fromLTRB(hPad, 0, hPad, bottomPad),
                sliver: DecoratedSliver(
                  decoration: BoxDecoration(
                    color: c.card,
                    borderRadius: BorderRadius.circular(QingyaRadius.md),
                    border: Border.all(color: c.hairline),
                    boxShadow: c.cardShadow,
                  ),
                  sliver: SliverPadding(
                    padding: const EdgeInsets.all(1),
                    sliver: SliverMainAxisGroup(
                      slivers: [
                        SliverToBoxAdapter(
                          child: Container(
                            height: 38,
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            decoration: BoxDecoration(
                              color: c.surfaceSubtle.withValues(alpha: 0.42),
                              borderRadius: const BorderRadius.vertical(
                                top: Radius.circular(QingyaRadius.md - 1),
                              ),
                              border: Border(
                                bottom: BorderSide(
                                  color: c.hairline,
                                  width: 0.8,
                                ),
                              ),
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  flex: 4,
                                  child: Text(
                                    '设备',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w500,
                                      color: c.textTertiary,
                                    ),
                                  ),
                                ),
                                SizedBox(
                                  width: ultraTable ? 160 : 132,
                                  child: Text(
                                    '版本',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w500,
                                      color: c.textTertiary,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                SizedBox(
                                  width: ultraTable ? 96 : 80,
                                  child: Text(
                                    '活跃',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w500,
                                      color: c.textTertiary,
                                    ),
                                  ),
                                ),
                                if (showActivityCol) ...[
                                  const SizedBox(width: 10),
                                  SizedBox(
                                    width: ultraTable ? 196 : 112,
                                    child: Text(
                                      '近 12 小时',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w500,
                                        color: c.textTertiary,
                                      ),
                                    ),
                                  ),
                                ],
                                const SizedBox(width: 12),
                                SizedBox(
                                  width: ultraTable ? 208 : 152,
                                  child: Text(
                                    '今日用量',
                                    textAlign: TextAlign.right,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w500,
                                      color: c.textTertiary,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                SizedBox(
                                  width: ultraTable ? 88 : 74,
                                  child: Text(
                                    '心跳',
                                    textAlign: TextAlign.right,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w500,
                                      color: c.textTertiary,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 44),
                              ],
                            ),
                          ),
                        ),
                        SliverList.builder(
                          itemCount: visibleMachines.length,
                          itemBuilder: (context, i) {
                            final m = visibleMachines[i];
                            return Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                if (i > 0)
                                  const QingyaDashedDivider(
                                    horizontalIndent: 16,
                                  ),
                                QingyaEntrance(
                                  key: ValueKey('device-row-${m.machineId}'),
                                  index: i,
                                  child: _DeviceFleetRow(
                                    machine: m,
                                    sessions: status.sessionsFor(m.machineId),
                                    todayMetrics: todayMap[m.machineName] ??
                                        todayMap[m.machineId],
                                    hourly12:
                                        hourly12Map[m.machineId] ?? const [],
                                    showActivityCol: showActivityCol,
                                    ultraTable: ultraTable,
                                    maxTodayUsage: maxTodayUsage,
                                    latestTag: latestRel?.tag,
                                    isOutdated: isMachineUpgradeAvailable(
                                      m,
                                      latestRel,
                                    ),
                                    isDigestMismatch: latestRel != null &&
                                        m.online &&
                                        evaluateMonitorUpgrade(m, latestRel)
                                                .status ==
                                            MonitorUpgradeStatus.digestMismatch,
                                    upgradeCommand: upgradeState
                                        .visibleForMachine(m.machineId),
                                    onTap: () => _openDevice(context, m),
                                    onAction: (act) =>
                                        _handleRowAction(act, m, latestRel),
                                  ),
                                ),
                              ],
                            );
                          },
                        ),
                        if (!conn.isLocalMode &&
                            effectiveFilter == _DeviceQuickFilter.all)
                          SliverToBoxAdapter(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const QingyaDashedDivider(horizontalIndent: 16),
                                Material(
                                  color: Colors.transparent,
                                  child: InkWell(
                                    hoverColor: c.surfaceSubtle
                                        .withValues(alpha: 0.45),
                                    borderRadius: const BorderRadius.vertical(
                                      bottom: Radius.circular(
                                        QingyaRadius.md - 1,
                                      ),
                                    ),
                                    onTap: () =>
                                        showAddDevicePairingDialog(context, ref),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 16,
                                        vertical: 11,
                                      ),
                                      child: Row(
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
                                        children: [
                                          Icon(
                                            Icons.add_rounded,
                                            size: 15,
                                            color: c.textTertiary,
                                          ),
                                          const SizedBox(width: 6),
                                          Text(
                                            '接入更多设备',
                                            style: TextStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.w500,
                                              color: c.textTertiary,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: EdgeInsets.fromLTRB(hPad, 0, hPad, bottomPad),
                sliver: SliverList.builder(
                  itemCount: visibleMachines.length,
                  itemBuilder: (context, i) {
                    final m = visibleMachines[i];
                    return Padding(
                      padding: EdgeInsets.only(top: i == 0 ? 0 : 12),
                      child: QingyaEntrance(
                        key: ValueKey('device-card-${m.machineId}'),
                        index: i,
                        child: _DeviceCard(
                          machine: m,
                          sessions: status.sessionsFor(m.machineId),
                          todayMetrics:
                              todayMap[m.machineName] ?? todayMap[m.machineId],
                          hourly12: hourly12Map[m.machineId] ?? const [],
                          maxTodayUsage: maxTodayUsage,
                          latestTag: latestRel?.tag,
                          isOutdated: isMachineUpgradeAvailable(m, latestRel),
                          upgradeCommand:
                              upgradeState.visibleForMachine(m.machineId),
                          onTap: () => _openDevice(context, m),
                          onAction: (act) =>
                              _handleRowAction(act, m, latestRel),
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        );
      },
    );

    final scrollBody = wide
        ? Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: kQingyaFluidMaxWidth),
              child: listContent,
            ),
          )
        : QingyaRefreshIndicator(
            onRefresh: _refresh,
            child: listContent,
          );

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: '设备',
            titleTrailing: wide && machines.isNotEmpty
                ? Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2.5,
                    ),
                    decoration: BoxDecoration(
                      color: c.surfaceSubtle,
                      borderRadius: BorderRadius.circular(QingyaRadius.pill),
                    ),
                    child: Text(
                      '$onlineCount/${machines.length}',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        fontFeatures: kTabularFigures,
                        color: c.textSecondary,
                      ),
                    ),
                  )
                : null,
            showMobileSettings: true,
            actions: [
              if (wide)
                QingyaHeaderActionPill(
                  label: '添加设备',
                  icon: Icons.add_rounded,
                  primary: true,
                  onTap: () => showAddDevicePairingDialog(context, ref),
                )
              else
                QingyaHeaderIconButton(
                  icon: Icons.add_rounded,
                  tooltip: '添加设备',
                  onTap: () => showAddDevicePairingDialog(context, ref),
                ),
              if (wide)
                QingyaHeaderIconButton(
                  icon: Icons.refresh_rounded,
                  tooltip: '刷新',
                  loading: status.loading || _opBusy || upgradeState.hasActive,
                  onTap: _refresh,
                ),
            ],
          ),
          Expanded(child: scrollBody),
        ],
      ),
    );
  }
}

class _DeviceFleetRow extends StatelessWidget {
  const _DeviceFleetRow({
    required this.machine,
    required this.sessions,
    required this.todayMetrics,
    required this.hourly12,
    required this.showActivityCol,
    this.ultraTable = false,
    required this.maxTodayUsage,
    required this.latestTag,
    required this.isOutdated,
    this.isDigestMismatch = false,
    this.upgradeCommand,
    required this.onTap,
    required this.onAction,
  });

  final Machine machine;
  final List<Session> sessions;
  final UsageMetrics? todayMetrics;
  final List<int> hourly12;
  final bool showActivityCol;
  final bool ultraTable;
  final int maxTodayUsage;
  final String? latestTag;
  final bool isOutdated;
  final bool isDigestMismatch;
  final MachineCommand? upgradeCommand;
  final VoidCallback onTap;
  final ValueChanged<String> onAction;

  IconData get _platformIcon {
    final p = machine.platform.toLowerCase();
    if (p.contains('darwin') || p.contains('mac')) {
      return Icons.laptop_mac_rounded;
    }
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
        hoverColor: c.surfaceSubtle.withValues(alpha: 0.55),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              Expanded(
                flex: 4,
                child: Row(
                  children: [
                    if (machine.online && active.isNotEmpty)
                      QingyaBreathingDot(
                        color: confirmCount > 0 ? c.confirm : c.done,
                        size: 7.5,
                        breathing: true,
                      )
                    else
                      OnlineDot(online: machine.online, size: 7.5),
                    const SizedBox(width: 12),
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: (machine.online && active.isNotEmpty)
                            ? (confirmCount > 0 ? c.confirmSoft : c.doneSoft)
                                .withValues(alpha: c.isDark ? 0.45 : 0.72)
                            : c.surfaceSubtle,
                        borderRadius: BorderRadius.circular(QingyaRadius.sm),
                        border: Border.all(
                          color: (machine.online && active.isNotEmpty)
                              ? (confirmCount > 0 ? c.confirm : c.done)
                                  .withValues(alpha: c.isDark ? 0.30 : 0.22)
                              : c.hairline,
                          width: 0.7,
                        ),
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        _platformIcon,
                        size: 17,
                        color: machine.online ? c.textPrimary : c.textTertiary,
                      ),
                    ),
                    const SizedBox(width: 12),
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
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: c.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  platformDisplayName(machine.platform),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: c.textTertiary,
                                  ),
                                ),
                              ),
                              if (machine.mcpGateway != null) ...[
                                const SizedBox(width: 8),
                                DeviceMcpGatewayBadge(
                                  machine: machine,
                                  compact: true,
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              SizedBox(
                width: ultraTable ? 160 : 132,
                child: Row(
                  children: [
                    Flexible(
                      child: Text(
                        _formatDisplayVersion(machine.version),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: qingyaMonoStyle(
                          size: 12,
                          color: c.textSecondary,
                        ),
                      ),
                    ),
                    if (upgradeCommand != null &&
                        (upgradeCommand!.isActive ||
                            upgradeCommand!.isRolledBack ||
                            upgradeCommand!.status == 'failed' ||
                            upgradeCommand!.isTimedOut)) ...[
                      const SizedBox(width: 6),
                      UpgradeInlinePill(
                        command: upgradeCommand!,
                        onTap: onTap,
                      ),
                    ] else if (isOutdated && latestTag != null) ...[
                      const SizedBox(width: 6),
                      InkWell(
                        borderRadius: BorderRadius.circular(QingyaRadius.pill),
                        onTap: () => onAction('upgrade'),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2.5,
                          ),
                          decoration: BoxDecoration(
                            color: isDigestMismatch
                                ? c.surfaceSubtle
                                : c.workingSoft,
                            borderRadius:
                                BorderRadius.circular(QingyaRadius.pill),
                          ),
                          child: Text(
                            isDigestMismatch ? '构建差异' : '可更新',
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              color: isDigestMismatch
                                  ? c.textSecondary
                                  : c.working,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: ultraTable ? 96 : 80,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: _DeviceBadge(
                    label: active.isEmpty ? '空闲' : '${active.length} 活跃',
                    color: confirmCount > 0
                        ? c.confirm
                        : (workingCount > 0 ? c.working : c.textTertiary),
                    bg: confirmCount > 0
                        ? c.confirmSoft
                        : (workingCount > 0 ? c.workingSoft : c.surfaceSubtle),
                  ),
                ),
              ),
              if (showActivityCol) ...[
                const SizedBox(width: 10),
                SizedBox(
                  width: ultraTable ? 196 : 112,
                  child: DeviceMiniActivityBar(
                    hourlyValues: hourly12,
                    online: machine.online,
                    hasConfirm: confirmCount > 0,
                    height: 13,
                  ),
                ),
              ],
              const SizedBox(width: 12),
              SizedBox(
                width: ultraTable ? 208 : 152,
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
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: todayUsage > 0 ? c.textPrimary : c.textTertiary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                    const SizedBox(height: 5),
                    if (!showActivityCol)
                      DeviceMiniActivityBar(
                        hourlyValues: hourly12,
                        online: machine.online,
                        hasConfirm: confirmCount > 0,
                        height: 8,
                      )
                    else
                      _QingyaUsageCapsuleTrack(
                        ratio: todayUsage > 0 ? math.max(0.05, usageRatio) : 0,
                        color: c.primary,
                        height: 3.5,
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: ultraTable ? 88 : 74,
                child: Text(
                  formatRelativeTime(machine.lastSeenAt, empty: '—'),
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 12,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _DeviceActionMenu(
                machine: machine,
                latestTag: latestTag,
                upgrading: upgradeCommand?.isActive == true,
                onAction: onAction,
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
    required this.hourly12,
    required this.maxTodayUsage,
    required this.latestTag,
    required this.isOutdated,
    this.upgradeCommand,
    required this.onTap,
    required this.onAction,
  });

  final Machine machine;
  final List<Session> sessions;
  final UsageMetrics? todayMetrics;
  final List<int> hourly12;
  final int maxTodayUsage;
  final String? latestTag;
  final bool isOutdated;
  final MachineCommand? upgradeCommand;
  final VoidCallback onTap;
  final ValueChanged<String> onAction;

  IconData get _platformIcon {
    final p = machine.platform.toLowerCase();
    if (p.contains('darwin') || p.contains('mac')) {
      return Icons.laptop_mac_rounded;
    }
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

    final Color? topAccent = confirmCount > 0
        ? c.confirm
        : (workingCount > 0
            ? c.working
            : (machine.online ? c.done.withValues(alpha: 0.55) : null));

    return QingyaTapScale(
      onTap: onTap,
      child: Container(
        decoration: BoxDecoration(
          color: confirmCount > 0
              ? Color.lerp(c.card, c.confirm, c.isDark ? 0.06 : 0.025)
              : c.card,
          borderRadius: BorderRadius.circular(QingyaRadius.md),
          border: Border.all(
            color: confirmCount > 0
                ? c.confirm.withValues(alpha: 0.35)
                : c.hairline,
            width: 0.9,
          ),
          boxShadow: c.cardShadow,
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            hoverColor: c.surfaceSubtle.withValues(alpha: 0.45),
            onTap: onTap,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (topAccent != null)
                  SizedBox(
                    height: confirmCount > 0 ? 2.2 : 1.8,
                    child: ColoredBox(color: topAccent),
                  ),
                Padding(
                  padding: const EdgeInsets.all(15),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 38,
                            height: 38,
                            decoration: BoxDecoration(
                              color: (machine.online && active.isNotEmpty)
                                  ? (confirmCount > 0
                                          ? c.confirmSoft
                                          : c.doneSoft)
                                      .withValues(
                                        alpha: c.isDark ? 0.45 : 0.72,
                                      )
                                  : c.surfaceSubtle,
                              borderRadius:
                                  BorderRadius.circular(QingyaRadius.sm),
                              border: Border.all(
                                color: (machine.online && active.isNotEmpty)
                                    ? (confirmCount > 0 ? c.confirm : c.done)
                                        .withValues(
                                          alpha: c.isDark ? 0.30 : 0.22,
                                        )
                                    : c.hairline,
                                width: 0.7,
                              ),
                            ),
                            alignment: Alignment.center,
                            child: Icon(
                              _platformIcon,
                              size: 19,
                              color: machine.online
                                  ? c.textPrimary
                                  : c.textTertiary,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Flexible(
                                      child: Text(
                                        machine.machineName,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 15,
                                          fontWeight: FontWeight.w600,
                                          color: c.textPrimary,
                                        ),
                                      ),
                                    ),
                                    if (upgradeCommand != null &&
                                        (upgradeCommand!.isActive ||
                                            upgradeCommand!.isRolledBack ||
                                            upgradeCommand!.status ==
                                                'failed' ||
                                            upgradeCommand!.isTimedOut)) ...[
                                      const SizedBox(width: 8),
                                      UpgradeInlinePill(
                                        command: upgradeCommand!,
                                      ),
                                    ] else if (isOutdated &&
                                        latestTag != null) ...[
                                      const SizedBox(width: 8),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 7,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: c.workingSoft,
                                          borderRadius: BorderRadius.circular(
                                            QingyaRadius.pill,
                                          ),
                                        ),
                                        child: Text(
                                          '可更新',
                                          style: TextStyle(
                                            fontSize: 10.5,
                                            fontWeight: FontWeight.w600,
                                            color: c.working,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                                const SizedBox(height: 3),
                                Row(
                                  children: [
                                    if (machine.online && active.isNotEmpty)
                                      QingyaBreathingDot(
                                        color: confirmCount > 0
                                            ? c.confirm
                                            : c.done,
                                        size: 7,
                                        breathing: true,
                                      )
                                    else
                                      OnlineDot(
                                        online: machine.online,
                                        size: 7,
                                      ),
                                    const SizedBox(width: 6),
                                    Text(
                                      machine.online ? '在线' : '离线',
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w500,
                                        color: machine.online
                                            ? c.online
                                            : c.offline,
                                      ),
                                    ),
                                    Flexible(
                                      child: Text(
                                        ' · ${platformDisplayName(machine.platform)}'
                                        '${machine.version.isNotEmpty ? ' · ${_formatDisplayVersion(machine.version)}' : ''}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12,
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
                          _DeviceActionMenu(
                            machine: machine,
                            latestTag: latestTag,
                            upgrading: upgradeCommand?.isActive == true,
                            onAction: onAction,
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                _DeviceBadge(
                                  label: active.isEmpty
                                      ? '无活跃会话'
                                      : '${active.length} 个活跃',
                                  color: confirmCount > 0
                                      ? c.confirm
                                      : (workingCount > 0
                                          ? c.working
                                          : c.textSecondary),
                                  bg: confirmCount > 0
                                      ? c.confirmSoft
                                      : (workingCount > 0
                                          ? c.workingSoft
                                          : c.surfaceSubtle),
                                ),
                                DeviceMcpGatewayBadge(
                                  machine: machine,
                                  compact: true,
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            formatRelativeTime(machine.lastSeenAt, empty: '—'),
                            style: TextStyle(
                              fontSize: 11.5,
                              color: c.textTertiary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      const QingyaDashedDivider(),
                      const SizedBox(height: 11),
                      Row(
                        children: [
                          Text(
                            '今日用量',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: c.textTertiary,
                            ),
                          ),
                          const Spacer(),
                          Text(
                            todayUsage > 0
                                ? '${formatTokens(todayUsage)} · ${formatUsd(todayMetrics?.estimatedCostUsd, priced: todayMetrics?.priced ?? false)}'
                                : '暂无',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: todayUsage > 0
                                  ? c.textPrimary
                                  : c.textTertiary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      _QingyaUsageCapsuleTrack(
                        ratio: todayUsage > 0 ? math.max(0.04, usageRatio) : 0,
                        color: c.primary,
                        height: 3.5,
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Text(
                            '近 12 小时',
                            style:
                                TextStyle(fontSize: 11, color: c.textTertiary),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: DeviceMiniActivityBar(
                              hourlyValues: hourly12,
                              online: machine.online,
                              hasConfirm: confirmCount > 0,
                              height: 12,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DeviceActionMenu extends StatelessWidget {
  const _DeviceActionMenu({
    required this.machine,
    required this.latestTag,
    this.upgrading = false,
    required this.onAction,
  });

  final Machine machine;
  final String? latestTag;
  final bool upgrading;
  final ValueChanged<String> onAction;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return PopupMenuButton<String>(
      tooltip: '更多操作',
      useRootNavigator: true,
      onSelected: onAction,
      itemBuilder: (_) => [
        const PopupMenuItem(
          value: 'detail',
          height: 40,
          child: Text('查看详情', style: TextStyle(fontSize: 13)),
        ),
        PopupMenuItem(
          value: 'upgrade',
          enabled: machine.online && !upgrading,
          height: 40,
          child: Text(
            upgrading
                ? '正在远程升级…'
                : (latestTag != null ? '远程升级 ($latestTag)' : '远程升级'),
            style: const TextStyle(fontSize: 13),
          ),
        ),
        PopupMenuItem(
          value: 'rescan',
          enabled: machine.online,
          height: 40,
          child: const Text('重新扫描日志', style: TextStyle(fontSize: 13)),
        ),
        const PopupMenuDivider(),
        const PopupMenuItem(
          value: 'rename',
          height: 40,
          child: Text('重命名', style: TextStyle(fontSize: 13)),
        ),
        PopupMenuItem(
          value: 'delete',
          height: 40,
          child: Text(
            '删除设备',
            style: TextStyle(
              fontSize: 13,
              color: c.confirm,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
      ],
      child: Container(
        width: 34,
        height: 34,
        decoration: BoxDecoration(
          color: c.surfaceSubtle.withValues(alpha: 0.75),
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
        ),
        alignment: Alignment.center,
        child: Icon(
          Icons.more_horiz_rounded,
          size: 18,
          color: c.textSecondary,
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
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
          color: color,
          fontFeatures: kTabularFigures,
        ),
      ),
    );
  }
}

String _formatDisplayVersion(String raw) {
  final t = raw.trim();
  if (t.isEmpty) return '—';
  if (t.startsWith('v') || t.startsWith('V')) return t;
  if (t.isNotEmpty && t.codeUnitAt(0) >= 48 && t.codeUnitAt(0) <= 57) {
    return 'v$t';
  }
  return t;
}

String _formatUptime(int seconds) {
  if (seconds <= 0) return '刚刚启动';
  final d = seconds ~/ 86400;
  final h = (seconds % 86400) ~/ 3600;
  final m = (seconds % 3600) ~/ 60;
  if (d > 0) return '运行 $d天$h小时';
  if (h > 0) return '运行 $h小时$m分';
  return '运行 ${m > 0 ? m : 1}分钟';
}

/// 设备页顶部的中心服务端状态与远程升级卡片。
class _ServerOverviewCard extends StatelessWidget {
  const _ServerOverviewCard({
    required this.connection,
    required this.state,
    required this.latestRel,
    required this.onUpgrade,
  });

  final ActiveConnection connection;
  final ServerInfoState state;
  final ReleaseInfo? latestRel;
  final ValueChanged<String> onUpgrade;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final info = state.info!;
    final eval = info.evaluateUpgrade(latestRel);
    final hostLabel = () {
      final uri = Uri.tryParse(connection.baseUrl);
      if (uri != null && uri.host.isNotEmpty) return uri.host;
      return connection.baseUrl;
    }();
    final isActive = state.upgrading || info.upgrade.isActive || state.waitingRestart;
    final isNewer = eval?.status == MonitorUpgradeStatus.newerVersion ||
        eval?.status == MonitorUpgradeStatus.devOrUnknown;
    final isMismatch = eval?.status == MonitorUpgradeStatus.digestMismatch;
    final targetTag = eval?.targetTag ?? latestRel?.tag ?? '';
    final statusColor = isActive
        ? c.primary
        : (info.upgrade.isFailed || (state.error != null && state.error!.isNotEmpty)
            ? c.confirm
            : (isNewer ? c.working : c.done));

    final String subtitleText;
    if (state.waitingRestart) {
      subtitleText = '正在重启并等待上线…';
    } else if (info.upgrade.isActive) {
      subtitleText = info.upgrade.message.isNotEmpty
          ? info.upgrade.message
          : '${info.upgrade.stageLabel}…';
    } else if (state.error != null && state.error!.isNotEmpty) {
      subtitleText = state.error!;
    } else if (info.upgrade.isFailed && info.upgrade.message.isNotEmpty) {
      subtitleText = info.upgrade.message;
    } else if (state.notice != null && state.notice!.isNotEmpty) {
      subtitleText = state.notice!;
    } else {
      subtitleText = [
        if (info.os.isNotEmpty || info.arch.isNotEmpty)
          '${platformDisplayName(info.os)}${info.arch.isNotEmpty ? ' · ${info.arch}' : ''}',
        _formatUptime(info.uptimeSec),
        '${info.onlineMachineCount}/${info.machineCount} 设备在线',
      ].join(' · ');
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(
          color: isActive ? c.primary.withValues(alpha: 0.35) : c.hairline,
        ),
        boxShadow: c.cardShadow,
      ),
      child: Row(
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: c.surfaceSubtle,
              borderRadius: BorderRadius.circular(9),
            ),
            child: Icon(
              Icons.cloud_done_outlined,
              size: 18,
              color: statusColor,
            ),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    OnlineDot(online: !state.waitingRestart, size: 7),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        hostLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: c.surfaceSubtle,
                        borderRadius: BorderRadius.circular(QingyaRadius.pill),
                      ),
                      child: Text(
                        '中心服务端',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: c.textSecondary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      _formatDisplayVersion(info.version),
                      style: qingyaMonoStyle(
                        size: 11.5,
                        color: c.textSecondary,
                      ),
                    ),
                    if (isMismatch && !isActive) ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 1.5,
                        ),
                        decoration: BoxDecoration(
                          color: c.surfaceSubtle,
                          borderRadius: BorderRadius.circular(QingyaRadius.pill),
                        ),
                        child: Text(
                          '构建差异',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: c.textSecondary,
                          ),
                        ),
                      ),
                    ] else if (isNewer && !isActive) ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 1.5,
                        ),
                        decoration: BoxDecoration(
                          color: c.workingSoft,
                          borderRadius: BorderRadius.circular(QingyaRadius.pill),
                        ),
                        child: Text(
                          '可更新',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: c.working,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  subtitleText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: (info.upgrade.isFailed ||
                            (state.error != null && state.error!.isNotEmpty))
                        ? c.confirm
                        : (state.notice != null && state.notice!.isNotEmpty
                            ? c.done
                            : c.textTertiary),
                  ),
                ),
              ],
            ),
          ),
          if (info.upgradeEnabled) ...[
            const SizedBox(width: 10),
            if (isActive)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: c.primarySoft,
                  borderRadius: BorderRadius.circular(QingyaRadius.pill),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(
                        strokeWidth: 1.8,
                        color: c.primary,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      state.waitingRestart
                          ? '重启中'
                          : (info.upgrade.stageLabel.isNotEmpty
                              ? info.upgrade.stageLabel
                              : '升级中'),
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: c.primary,
                      ),
                    ),
                  ],
                ),
              )
            else
              OutlinedButton.icon(
                onPressed: () => onUpgrade(targetTag),
                style: OutlinedButton.styleFrom(
                  foregroundColor: isNewer ? c.working : c.textSecondary,
                  side: BorderSide(
                    color: isNewer
                        ? c.working.withValues(alpha: 0.45)
                        : c.hairline,
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  minimumSize: const Size(0, 32),
                ),
                icon: const Icon(Icons.system_update_alt_rounded, size: 14),
                label: Text(
                  isNewer
                      ? '升级服务端'
                      : (isMismatch ? '同步官方包' : '重装/升级'),
                  style: const TextStyle(fontSize: 12),
                ),
              ),
          ],
        ],
      ),
    );
  }
}

/// 无框轻芽机群脉搏栏：与代理页、会话页共享同一顶部脉搏韵律，右侧按需展示快筛分段。
class _DeviceFleetPulseBar extends StatelessWidget {
  const _DeviceFleetPulseBar({
    required this.totalMachines,
    required this.onlineCount,
    required this.activeSessions,
    required this.confirmCount,
    required this.todayUsage,
    required this.todayCost,
    required this.priced,
    required this.gatewayRunningCount,
    required this.filter,
    required this.onFilterChanged,
  });

  final int totalMachines;
  final int onlineCount;
  final int activeSessions;
  final int confirmCount;
  final int todayUsage;
  final double todayCost;
  final bool priced;
  final int gatewayRunningCount;
  final _DeviceQuickFilter filter;
  final ValueChanged<_DeviceQuickFilter> onFilterChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final dotColor = confirmCount > 0
        ? c.confirm
        : (onlineCount > 0 ? c.done : c.offline);
    final breathing = confirmCount > 0 || activeSessions > 0;

    Widget statSpan(String value, String label, {Color? valueColor}) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            value,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: valueColor ?? c.textPrimary,
              fontFeatures: kTabularFigures,
            ),
          ),
          if (label.isNotEmpty) ...[
            const SizedBox(width: 3),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                color: c.textTertiary,
              ),
            ),
          ],
        ],
      );
    }

    Widget dotSep() => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Text('·', style: TextStyle(color: c.textTertiary)),
        );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              runSpacing: 6,
              children: [
                QingyaBreathingDot(
                  color: dotColor,
                  size: 7,
                  breathing: breathing,
                ),
                const SizedBox(width: 8),
                statSpan(
                  '$onlineCount/$totalMachines',
                  '台在线',
                  valueColor: onlineCount > 0 ? c.done : c.textTertiary,
                ),
                if (activeSessions > 0) ...[
                  dotSep(),
                  statSpan(
                    '$activeSessions',
                    '个活跃会话',
                    valueColor: confirmCount > 0 ? c.confirm : c.working,
                  ),
                ],
                if (todayUsage > 0) ...[
                  dotSep(),
                  statSpan(
                    formatTokens(todayUsage, empty: '0'),
                    priced && todayCost > 0
                        ? '今日用量 (${formatUsd(todayCost, priced: true)})'
                        : '今日用量',
                  ),
                ],
                if (gatewayRunningCount > 0) ...[
                  dotSep(),
                  statSpan('$gatewayRunningCount', '网关运行'),
                ],
              ],
            ),
          ),
          if (totalMachines >= 2) ...[
            const SizedBox(width: 12),
            SegmentedToggle<_DeviceQuickFilter>(
              compact: true,
              value: filter,
              options: const [
                (_DeviceQuickFilter.all, '全部'),
                (_DeviceQuickFilter.online, '在线'),
                (_DeviceQuickFilter.active, '活跃'),
              ],
              onChanged: onFilterChanged,
            ),
          ],
        ],
      ),
    );
  }
}

/// 轻芽渐变胶囊用量轨（与首页今日渠道及用量页排行共用同一微质感）。
class _QingyaUsageCapsuleTrack extends StatelessWidget {
  const _QingyaUsageCapsuleTrack({
    required this.ratio,
    required this.color,
    this.height = 3.5,
  });

  final double ratio;
  final Color color;
  final double height;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final clamped = ratio.clamp(0.0, 1.0);
    return Container(
      height: height,
      decoration: BoxDecoration(
        color: c.surfaceSubtle,
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
      ),
      alignment: Alignment.centerLeft,
      child: clamped <= 0
          ? null
          : FractionallySizedBox(
              widthFactor: clamped,
              child: Container(
                height: height,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [color.withValues(alpha: 0.72), color],
                  ),
                  borderRadius: BorderRadius.circular(QingyaRadius.pill),
                ),
              ),
            ),
    );
  }
}

/// 设备详情页（手机端全屏 / 桌面端毛玻璃抽屉嵌入 / 本地单机模式主视图）。
class DeviceDetailPage extends ConsumerStatefulWidget {
  const DeviceDetailPage({
    super.key,
    required this.machineId,
    this.embedded = false,
    this.singleMachineMode = false,
  });

  final String machineId;
  final bool embedded;
  final bool singleMachineMode;

  @override
  ConsumerState<DeviceDetailPage> createState() => _DeviceDetailPageState();
}

class _DeviceDetailPageState extends ConsumerState<DeviceDetailPage> {
  bool _showIdle = false;
  bool _remoteBusy = false;
  String? _remoteHint;

  RestClient? _restClient() {
    final conn = ref.read(activeConnectionProvider);
    if (!conn.canRequestApi) {
      return null;
    }
    return RestClient(baseUrl: conn.baseUrl, apiKey: conn.apiKey);
  }

  Future<void> _refreshLocalDetail() async {
    await Future.wait([
      ref.read(statusRepositoryProvider.notifier).refresh(),
      ref.read(todayOverviewUsageProvider.notifier).refresh(),
    ]);
    ref.invalidate(deviceUsageProvider(widget.machineId));
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _handleRemoteUpgrade(Machine? machine) async {
    final conn = ref.read(activeConnectionProvider);
    if (conn.isLocalMode) {
      _showSnack('本地单机模式不支持远程升级');
      return;
    }
    final client = _restClient();
    if (client == null) {
      _showSnack('当前无法执行远程升级');
      return;
    }
    setState(() {
      _remoteBusy = true;
      _remoteHint = '正在检查最新版本与校验和…';
    });
    try {
      // 强制刷新服务端缓存的 Release 元数据，同时静默同步最新设备状态以获取最新版本号与校验和。
      final latest = await client.fetchLatestRelease(refresh: true);
      await ref.read(statusRepositoryProvider.notifier).softRefresh();
      if (!mounted) return;
      Machine? freshMachine = machine;
      for (final m in ref.read(statusRepositoryProvider).machines) {
        if (m.machineId == widget.machineId) {
          freshMachine = m;
          break;
        }
      }
      if (freshMachine == null) {
        _showSnack('未找到设备信息');
        return;
      }
      final eval = evaluateMonitorUpgrade(freshMachine, latest);
      if (!eval.needsUpgrade) {
        final msg = eval.hasDigestVerified
            ? '已是最新版本（${eval.targetTag}，文件校验一致），无需更新'
            : '已是最新版本（${eval.targetTag}），无需更新';
        _showSnack(msg);
        return;
      }

      final dialogTitle = switch (eval.status) {
        MonitorUpgradeStatus.digestMismatch => '检测到构建差异',
        MonitorUpgradeStatus.devOrUnknown => '升级至正式版',
        _ => '发现新版本',
      };
      final dialogContent = switch (eval.status) {
        MonitorUpgradeStatus.digestMismatch =>
          '版本号同为 ${eval.targetTag}，但程序文件校验和与官方发布包不一致：\n'
              '· 当前设备：${eval.shortLocalSha}\n'
              '· 官方构建：${eval.shortRemoteSha}\n\n'
              '覆盖同步完成后该设备监测端会自动重启。',
        MonitorUpgradeStatus.devOrUnknown =>
          '当前版本：${eval.currentVersion.isEmpty ? '未知' : eval.currentVersion}（非正式发行版本）\n'
              '目标版本：${eval.targetTag}'
              '${eval.shortRemoteSha.isNotEmpty ? '\n官方校验：${eval.shortRemoteSha}' : ''}\n\n'
              '升级完成后该设备监测端会自动重启。',
        _ =>
          '当前版本：${eval.currentVersion}\n'
              '目标版本：${eval.targetTag}'
              '${eval.shortRemoteSha.isNotEmpty ? '\n官方校验：${eval.shortRemoteSha}' : ''}\n\n'
              '升级完成后该设备监测端会自动重启。',
      };
      final actionLabel = switch (eval.status) {
        MonitorUpgradeStatus.digestMismatch => '覆盖同步',
        MonitorUpgradeStatus.devOrUnknown => '升级至正式版',
        _ => '立即升级',
      };

      final drainWarning = mcpUpgradeDrainWarningText([freshMachine]);
      final confirm = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(dialogTitle),
          content: Text(
            '$dialogContent\n\n升级任务将托管至后端分步执行（下载 → 预检 → 重启 → 上线确认），失败会自动回滚，关闭页面不会丢失进度。$drainWarning',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(actionLabel),
            ),
          ],
        ),
      );
      if (confirm != true || !mounted) return;

      await ref.read(upgradeRepositoryProvider.notifier).startSingleUpgrade(
            machine: freshMachine,
            targetVersion: eval.targetTag,
            sha256: eval.remoteSha256,
          );
      if (!mounted) return;
      _showSnack('已提交至后端升级（${eval.targetTag}），进度将实时更新');
    } catch (e) {
      _showSnack('远程升级失败：$e');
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
    final conn = ref.read(activeConnectionProvider);
    final client = _restClient();
    if (client == null) {
      _showSnack(conn.isLocalMode ? '本机服务尚未就绪' : '当前无法调整远程配置');
      return;
    }
    setState(() {
      _remoteBusy = true;
      _remoteHint = '正在读取采集设置…';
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
          '读取设置失败：${getCmd.errorMessage.isEmpty ? getCmd.status : getCmd.errorMessage}',
        );
        return;
      }
      final current = MonitorUsageConfig.fromJson(getCmd.resultMap!);
      setState(() {
        _remoteBusy = false;
        _remoteHint = null;
      });
      final editResult = await showQingyaAdaptiveSheet<_RemoteUsageConfigDraft>(
        context: context,
        desktopMaxWidth: 500,
        builder: (ctx) => _RemoteUsageConfigSheet(
          machineName: machine?.machineName ?? widget.machineId,
          initial: current,
        ),
      );
      if (editResult == null || !mounted) return;

      setState(() {
        _remoteBusy = true;
        _remoteHint = '正在保存设置…';
      });
      final updateCmd = await client.runMonitorCommand(
        machineId: widget.machineId,
        type: 'update_usage_config',
        payload: {
          'usage_enabled': editResult.usageEnabled,
          'report_interval_sec': editResult.reportIntervalSec,
          'usage_interval_sec': editResult.usageIntervalSec,
          'usage_discover_sec': editResult.usageDiscoverSec,
          'autostart_enabled': editResult.autostartEnabled,
          'usage_disabled_agents': editResult.disabledAgents,
          if (current.os == 'windows') 'usage_wsl_mode': editResult.wslMode,
          if (editResult.resetCursors) 'reset_cursors': true,
        },
        timeout: const Duration(seconds: 60),
      );
      if (!mounted) return;
      if (updateCmd.isSuccess) {
        _showSnack('采集设置已生效');
      } else {
        _showSnack(
          '保存失败：${updateCmd.errorMessage.isEmpty ? updateCmd.status : updateCmd.errorMessage}',
        );
      }
    } catch (e) {
      _showSnack('设置失败：$e');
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
      _showSnack('当前无法调整状态接入');
      return;
    }
    setState(() {
      _remoteBusy = true;
      _remoteHint = '正在读取状态接入情况…';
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
          '读取失败：${getCmd.errorMessage.isEmpty ? getCmd.status : getCmd.errorMessage}',
        );
        return;
      }
      final current = MonitorStatusConfig.fromJson(getCmd.resultMap!);
      setState(() {
        _remoteBusy = false;
        _remoteHint = null;
      });
      final draft = await showQingyaAdaptiveSheet<_RemoteStatusConfigDraft>(
        context: context,
        desktopMaxWidth: 560,
        mobileHeightFactor: 0.90,
        expandMobileHeight: true,
        builder: (ctx) => _RemoteStatusConfigSheet(
          machineName: machine?.machineName ?? widget.machineId,
          initial: current,
        ),
      );
      if (draft == null || !mounted) return;

      setState(() {
        _remoteBusy = true;
        _remoteHint = '正在更新状态接入…';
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
            '已保存（成功 $okCount 项，失败 $failCount 项：${firstErr.agent}）',
          );
        } else if (okCount > 0) {
          _showSnack('已更新 $okCount 个代理的实时状态接入');
        } else {
          _showSnack('状态接入设置已生效');
        }
      } else {
        _showSnack(
          '保存失败：${setupCmd.errorMessage.isEmpty ? setupCmd.status : setupCmd.errorMessage}',
        );
      }
    } catch (e) {
      _showSnack('操作失败：$e');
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
    final conn = ref.read(activeConnectionProvider);
    final client = _restClient();
    if (client == null) {
      _showSnack(conn.isLocalMode ? '本机服务尚未就绪' : '当前无法触发远程扫描');
      return;
    }
    final range = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重新扫描历史日志'),
        content: Text(
          conn.isLocalMode
              ? '将重新扫描本机的代理日志并补齐统计，不会产生重复数据。'
              : '将重新扫描这台设备上的代理日志并补齐统计，不会产生重复数据。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop('today'),
            child: const Text('今天'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop('week'),
            child: const Text('本周'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop('all'),
            child: const Text('全部历史'),
          ),
        ],
      ),
    );
    if (range == null || !mounted) return;

    final now = DateTime.now();
    Map<String, dynamic> payload;
    if (range == 'all') {
      payload = const {'reset_cursors': true};
    } else {
      final start = range == 'today'
          ? DateTime(now.year, now.month, now.day)
          : DateTime(now.year, now.month, now.day)
              .subtract(Duration(days: now.weekday - DateTime.monday));
      payload = {
        'rescan_from_ms': start.millisecondsSinceEpoch,
        'rescan_to_ms': now.millisecondsSinceEpoch + 1,
      };
    }

    setState(() {
      _remoteBusy = true;
      _remoteHint = '正在启动扫描…';
    });
    try {
      final cmd = await client.runMonitorCommand(
        machineId: widget.machineId,
        type: 'rescan_usage',
        payload: payload,
        timeout: const Duration(seconds: 60),
      );
      if (!mounted) return;
      if (cmd.isSuccess) {
        _showSnack(range == 'all' ? '已启动全部历史重扫' : '已启动${range == 'today' ? '今天' : '本周'}重扫');
      } else {
        _showSnack(
          '扫描失败：${cmd.errorMessage.isEmpty ? cmd.status : cmd.errorMessage}',
        );
      }
    } catch (e) {
      _showSnack('扫描失败：$e');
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
    if (widget.embedded ||
        (widget.singleMachineMode && isWideLayout(context))) {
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
        '/sessions/${Uri.encodeComponent(s.machineId)}/${Uri.encodeComponent(s.agent)}/${Uri.encodeComponent(s.sessionId)}',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final wide = isWideLayout(context);
    final conn = ref.watch(activeConnectionProvider);
    final isLocalSingle = widget.singleMachineMode || conn.isLocalMode;
    ref.watch(
      statusRepositoryProvider.select(
        (s) => s.machineDetailSignature(widget.machineId),
      ),
    );
    final status = ref.read(statusRepositoryProvider);
    final upgradeState = ref.watch(upgradeRepositoryProvider);
    final machineUpgrade =
        isLocalSingle ? null : upgradeState.visibleForMachine(widget.machineId);
    final isUpgrading = machineUpgrade?.isActive == true;
    final latestRelRaw = ref.watch(latestReleaseProvider).valueOrNull;
    final latestRel = isLocalSingle ? null : latestRelRaw;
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
    final upgradeEval = (latestRel != null && machine != null && online)
        ? evaluateMonitorUpgrade(machine, latestRel)
        : null;
    final isOutdated = upgradeEval?.needsUpgrade == true;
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

    final detailPad = widget.singleMachineMode && wide
        ? qingyaHorizontalPadding(context)
        : 16.0;

    final managementCard = DashboardCard(
      title: isLocalSingle ? '本机管理' : '远程管理',
      subtitle: _remoteHint ??
          (online
              ? (!isLocalSingle && isOutdated && upgradeEval != null
                  ? (upgradeEval.status == MonitorUpgradeStatus.digestMismatch
                      ? '版本号同为 ${upgradeEval.targetTag}，检测到构建差异'
                      : '发现可更新版本 ${upgradeEval.targetTag}')
                  : '${platformDisplayName(machine?.platform)}${(machine?.arch ?? '').isNotEmpty ? ' · ${machine!.arch}' : ''} · ${(machine?.version ?? '').isNotEmpty ? machine!.version : '在线'}')
              : (isLocalSingle ? '本机服务未连接' : '设备当前离线')),
      child: Row(
        children: [
          if (!isLocalSingle) ...[
            Expanded(
              child: _DeviceQuickActionTile(
                icon: Icons.system_update_alt_rounded,
                label: isUpgrading
                    ? machineUpgrade!.shortStageLabel
                    : (isOutdated
                        ? (upgradeEval?.status ==
                                MonitorUpgradeStatus.digestMismatch
                            ? '同步构建'
                            : '立即升级')
                        : '检查升级'),
                highlighted: isOutdated || isUpgrading,
                badgeDot: isOutdated && !isUpgrading,
                enabled: online && !_remoteBusy && !isUpgrading,
                onTap: () => _handleRemoteUpgrade(machine),
              ),
            ),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: _DeviceQuickActionTile(
              icon: Icons.tune_rounded,
              label: '采集设置',
              enabled: online && !_remoteBusy,
              onTap: () => _handleRemoteConfig(machine),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: _DeviceQuickActionTile(
              icon: Icons.hub_outlined,
              label: '状态接入',
              enabled: online && !_remoteBusy,
              onTap: () => _handleRemoteStatusConfig(machine),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: _DeviceQuickActionTile(
              icon: Icons.refresh_rounded,
              label: '重新扫描',
              enabled: online && !_remoteBusy,
              onTap: _handleRemoteRescan,
            ),
          ),
        ],
      ),
    );

    Widget buildUsageTrendCard({double chartHeight = 122}) => DashboardCard(
          title: '近 7 天用量',
          trailing: deviceUsage != null
              ? Text(
                  '今日 ${formatTokens(deviceUsage.today.metrics.realUsage, empty: '0')}',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.textSecondary,
                    fontFeatures: kTabularFigures,
                  ),
                )
              : null,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              MiniTrendChart(
                labels: sparkLabels,
                values: sparkValues,
                valueFormatter: (v) => formatTokens(v.round(), empty: '0'),
                height: chartHeight,
              ),
              if (agentUsageCounts.isNotEmpty) ...[
                const SizedBox(height: 14),
                Divider(height: 1, color: c.divider),
                const SizedBox(height: 12),
                AgentShareBar(
                  counts: agentUsageCounts,
                  valueFormatter: (n) => formatTokens(n, empty: '0'),
                  emptyText: '近 7 天暂无用量',
                ),
              ],
            ],
          ),
        );

    Widget buildSessionGrid(List<Session> items, {required bool twoCol}) {
      if (!twoCol || items.length <= 1) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < items.length; i++) ...[
              if (i > 0) const SizedBox(height: 10),
              SessionCard(
                session: items[i],
                compact: true,
                onTap: () => _openSession(context, items[i]),
              ),
            ],
          ],
        );
      }
      final rows = (items.length + 1) ~/ 2;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var r = 0; r < rows; r++) ...[
            if (r > 0) const SizedBox(height: 10),
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: SessionCard(
                      session: items[r * 2],
                      compact: true,
                      onTap: () => _openSession(context, items[r * 2]),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: r * 2 + 1 < items.length
                        ? SessionCard(
                            session: items[r * 2 + 1],
                            compact: true,
                            onTap: () => _openSession(context, items[r * 2 + 1]),
                          )
                        : const SizedBox.shrink(),
                  ),
                ],
              ),
            ),
          ],
        ],
      );
    }

    final techInfoSection = QingyaCollapsibleSection(
      title: '更多技术信息',
      child: Column(
        children: [
          _DeviceTechRow(label: '设备编号', value: widget.machineId),
          _DeviceTechRow(
            label: '系统平台',
            value: (machine?.arch ?? '').isNotEmpty
                ? '${platformDisplayName(machine?.platform)} (${machine!.arch})'
                : platformDisplayName(machine?.platform),
          ),
          if ((machine?.binarySha256 ?? '').isNotEmpty)
            _DeviceTechRow(
              label: '程序校验',
              value: machine!.binarySha256.length >= 12
                  ? machine.binarySha256.substring(0, 12)
                  : machine.binarySha256,
            ),
          _DeviceTechRow(
            label: '最近心跳',
            value: formatRelativeTime(
              machine?.lastSeenAt,
              empty: '—',
            ),
            isLast: true,
          ),
        ],
      ),
    );

    List<Widget> buildSessionsSection({required bool twoCol}) => [
          Text(
            '活跃会话（${active.length}）',
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: c.textSecondary,
            ),
          ),
          const SizedBox(height: 10),
          if (active.isEmpty)
            const DashboardCard(
              child: EmptyState(
                compact: true,
                icon: Icons.bolt_outlined,
                title: '当前没有活跃会话',
              ),
            )
          else
            buildSessionGrid(active, twoCol: twoCol),
          if (idle.isNotEmpty) ...[
            const SizedBox(height: 16),
            InkWell(
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              onTap: () => setState(() => _showIdle = !_showIdle),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(
                  children: [
                    Text(
                      '空闲会话（${idle.length}）',
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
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
              buildSessionGrid(idle, twoCol: twoCol),
            ],
          ],
        ];

    final detailList = LayoutBuilder(
      builder: (context, constraints) {
        // 本机桌面宽屏（>= 1240）升级为左右双栏工作台：左侧管控与配置，右侧用量趋势与实时会话网格
        final splitWorkstation =
            widget.singleMachineMode && constraints.maxWidth >= 1240;
        final rightSessionsTwoCol =
            splitWorkstation && constraints.maxWidth >= 1560;

        return QingyaScrollHost(
          builder: (context, scrollCtrl) => ListView(
            controller: scrollCtrl,
            physics:
                qingyaScrollPhysics(alwaysScrollable: widget.singleMachineMode),
            cacheExtent: kQingyaScrollCacheExtent,
            padding: EdgeInsets.fromLTRB(
              detailPad,
              16,
              detailPad,
              widget.singleMachineMode && !wide ? kFloatingDockClearance : 36,
            ),
            children: [
              if (widget.singleMachineMode)
                QingyaDisconnectBanner(
                  connected: status.connected,
                  error: status.error,
                  connection: conn,
                  onRetry: _refreshLocalDetail,
                ),
              if (splitWorkstation)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      flex: 5,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          managementCard,
                          if (!isLocalSingle && machineUpgrade != null) ...[
                            const SizedBox(height: 12),
                            UpgradeDeviceProgressCard(
                              command: machineUpgrade,
                              onDismiss: machineUpgrade.isTerminal
                                  ? () => ref
                                      .read(upgradeRepositoryProvider.notifier)
                                      .dismissCommand(machineUpgrade.id)
                                  : null,
                            ),
                          ],
                          const SizedBox(height: 14),
                          if (machine != null) ...[
                            DeviceWorkspaceCard(machine: machine),
                            const SizedBox(height: 14),
                            DeviceMcpGatewayCard(machine: machine),
                            const SizedBox(height: 14),
                            DeviceSkillsCard(machine: machine),
                            const SizedBox(height: 14),
                          ],
                          DeviceQuotaCard(
                            machineId: widget.machineId,
                            machineOnline: online,
                          ),
                          const SizedBox(height: 14),
                          techInfoSection,
                        ],
                      ),
                    ),
                    const SizedBox(width: 20),
                    Expanded(
                      flex: 7,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          buildUsageTrendCard(chartHeight: 184),
                          const SizedBox(height: 18),
                          ...buildSessionsSection(twoCol: rightSessionsTwoCol),
                        ],
                      ),
                    ),
                  ],
                )
              else ...[
                managementCard,
                if (!isLocalSingle && machineUpgrade != null) ...[
                  const SizedBox(height: 12),
                  UpgradeDeviceProgressCard(
                    command: machineUpgrade,
                    onDismiss: machineUpgrade.isTerminal
                        ? () => ref
                            .read(upgradeRepositoryProvider.notifier)
                            .dismissCommand(machineUpgrade.id)
                        : null,
                  ),
                ],
                const SizedBox(height: 14),
                if (machine != null) ...[
                  DeviceWorkspaceCard(machine: machine),
                  const SizedBox(height: 14),
                  DeviceMcpGatewayCard(machine: machine),
                  const SizedBox(height: 14),
                  DeviceSkillsCard(machine: machine),
                  const SizedBox(height: 14),
                ],
                DeviceQuotaCard(
                  machineId: widget.machineId,
                  machineOnline: online,
                ),
                buildUsageTrendCard(),
                const SizedBox(height: 18),
                ...buildSessionsSection(twoCol: false),
                const SizedBox(height: 16),
                techInfoSection,
              ],
            ],
          ),
        );
      },
    );

    final scrollBody = widget.singleMachineMode
        ? (wide
            ? Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints:
                      const BoxConstraints(maxWidth: kQingyaFluidMaxWidth),
                  child: detailList,
                ),
              )
            : QingyaRefreshIndicator(
                onRefresh: _refreshLocalDetail,
                child: detailList,
              ))
        : detailList;

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: widget.singleMachineMode ? '本机' : title,
            leading: (!widget.embedded && !widget.singleMachineMode)
                ? QingyaHeaderIconButton(
                    icon: Icons.arrow_back_ios_new_rounded,
                    tooltip: '返回',
                    onTap: () {
                      if (context.canPop()) {
                        context.pop();
                      } else {
                        context.go('/devices');
                      }
                    },
                  )
                : null,
            showMobileSettings: widget.singleMachineMode && !wide,
            titleTrailing: widget.singleMachineMode && machine != null
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      OnlineDot(online: online, size: 8),
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2.5,
                        ),
                        decoration: BoxDecoration(
                          color: c.surfaceSubtle,
                          borderRadius:
                              BorderRadius.circular(QingyaRadius.pill),
                        ),
                        child: Text(
                          machine.machineName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: c.textSecondary,
                          ),
                        ),
                      ),
                    ],
                  )
                : OnlineDot(online: online, size: 8),
            actions: [
              if (machine != null)
                QingyaHeaderIconButton(
                  icon: Icons.edit_outlined,
                  tooltip: '重命名',
                  onTap: () => showRenameMachineDialog(context, ref, machine!),
                ),
              if (machine != null && !isLocalSingle)
                QingyaHeaderIconButton(
                  icon: Icons.delete_outline_rounded,
                  tooltip: '删除设备',
                  onTap: () async {
                    final deleted = await showDeleteMachineDialog(
                      context,
                      ref,
                      machine!,
                    );
                    if (!deleted || !context.mounted) return;
                    if (widget.embedded) {
                      final stack = QingyaDrawerStack.maybeOf(context);
                      if (stack != null) {
                        stack.closeAll();
                      } else {
                        Navigator.of(context).pop();
                      }
                    } else if (context.canPop()) {
                      context.pop();
                    } else {
                      context.go('/devices');
                    }
                  },
                ),
              if (widget.singleMachineMode && wide)
                QingyaHeaderIconButton(
                  icon: Icons.refresh_rounded,
                  tooltip: '刷新',
                  loading: status.loading || _remoteBusy,
                  onTap: _refreshLocalDetail,
                ),
              if (widget.embedded)
                QingyaHeaderIconButton(
                  icon: Icons.close_rounded,
                  tooltip: '关闭',
                  onTap: () {
                    final stack = QingyaDrawerStack.maybeOf(context);
                    if (stack != null) {
                      stack.closeAll();
                    } else {
                      Navigator.of(context).pop();
                    }
                  },
                ),
            ],
          ),
          Expanded(child: scrollBody),
        ],
      ),
    );
  }
}

class _DeviceQuickActionTile extends StatelessWidget {
  const _DeviceQuickActionTile({
    required this.icon,
    required this.label,
    required this.enabled,
    required this.onTap,
    this.highlighted = false,
    this.badgeDot = false,
  });

  final IconData icon;
  final String label;
  final bool enabled;
  final VoidCallback onTap;
  final bool highlighted;
  final bool badgeDot;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final bg = highlighted && enabled
        ? c.primarySoft
        : c.surfaceSubtle.withValues(alpha: c.isDark ? 0.65 : 0.85);
    final borderColor = highlighted && enabled
        ? c.primary.withValues(alpha: 0.35)
        : c.hairline;
    final fg = !enabled
        ? c.textTertiary.withValues(alpha: 0.55)
        : (highlighted ? c.primary : c.textPrimary);

    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(QingyaRadius.sm),
      child: InkWell(
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        onTap: enabled ? onTap : null,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
            border: Border.all(color: borderColor),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Stack(
                clipBehavior: Clip.none,
                children: [
                  Icon(icon, size: 19, color: fg),
                  if (badgeDot && enabled)
                    Positioned(
                      right: -4,
                      top: -3,
                      child: Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: c.working,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 5),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: highlighted ? FontWeight.w600 : FontWeight.w500,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DeviceTechRow extends StatelessWidget {
  const _DeviceTechRow({
    required this.label,
    required this.value,
    this.isLast = false,
  });

  final String label;
  final String value;
  final bool isLast;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 8),
      decoration: isLast
          ? null
          : BoxDecoration(border: Border(bottom: BorderSide(color: c.divider))),
      child: Row(
        children: [
          Text(
            label,
            style: TextStyle(fontSize: 12, color: c.textTertiary),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: SelectableText(
              value,
              textAlign: TextAlign.end,
              style: qingyaMonoStyle(
                size: 12,
                color: c.textSecondary,
                tabular: false,
              ),
            ),
          ),
        ],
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
  final name = await showQingyaAdaptiveSheet<String>(
    context: context,
    desktopMaxWidth: 420,
    builder: (ctx) {
      final c = ctx.qingya;
      return Padding(
        padding: const EdgeInsets.fromLTRB(20, 14, 20, 22),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '重命名设备',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: c.textPrimary,
              ),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: controller,
              autofocus: true,
              maxLength: 40,
              style: TextStyle(fontSize: 14.5, color: c.textPrimary),
              decoration: const InputDecoration(
                hintText: '输入易记的设备名',
                counterText: '',
              ),
              onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
            ),
            const SizedBox(height: 18),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Text('取消'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: () =>
                      Navigator.of(ctx).pop(controller.text.trim()),
                  child: const Text('保存'),
                ),
              ],
            ),
          ],
        ),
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
        SnackBar(content: Text('已更名为「$name」')),
      );
    }
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('改名失败：$e')),
      );
    }
  }
}

/// 弹出删除设备二次确认层，确认后直接永久删除该设备及其关联的全部数据。
Future<bool> showDeleteMachineDialog(
  BuildContext context,
  WidgetRef ref,
  Machine machine,
) async {
  final conn = ref.read(activeConnectionProvider);
  if (conn.isLocalMode) {
    return false;
  }
  final settings = ref.read(settingsProvider);
  final isLocalMonitor = !conn.demoMode &&
      settings.desktopMonitorEnabled &&
      DesktopMonitorController.instance.isLocalMachine(machine.machineId);

  final deleted = await showQingyaAdaptiveSheet<bool>(
    context: context,
    desktopMaxWidth: 440,
    builder: (ctx) {
      var deleting = false;
      String? errorText;
      return StatefulBuilder(
        builder: (ctx, setModalState) {
          final c = ctx.qingya;
          final extraHint = isLocalMonitor
              ? '检测到这是本机内置监测设备，确认删除时会同时关闭「自动监测本机」，避免删除后立刻重新上报。'
              : (machine.online
                  ? '该设备当前在线。如果远端监测端仍在运行，后续上报会重新生成记录，建议同时停用对应监测端。'
                  : null);

          Future<void> submit() async {
            if (deleting) return;
            setModalState(() {
              deleting = true;
              errorText = null;
            });
            try {
              await ref
                  .read(statusRepositoryProvider.notifier)
                  .deleteMachine(machine.machineId);
              if (ctx.mounted) {
                Navigator.of(ctx).pop(true);
              }
            } catch (e) {
              if (ctx.mounted) {
                setModalState(() {
                  deleting = false;
                  errorText = '删除失败：$e';
                });
              }
            }
          }

          return Padding(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 22),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '删除设备',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  '将永久删除「${machine.machineName}」及其关联的全部会话、历史记录、用量统计与额度数据，删除后无法恢复。',
                  style: TextStyle(
                    fontSize: 13.5,
                    height: 1.5,
                    color: c.textSecondary,
                  ),
                ),
                if (extraHint != null) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: c.confirmSoft,
                      borderRadius: BorderRadius.circular(QingyaRadius.md),
                      border: Border.all(
                        color: c.confirm.withValues(alpha: 0.28),
                      ),
                    ),
                    child: Text(
                      extraHint,
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.45,
                        color: c.confirm,
                      ),
                    ),
                  ),
                ],
                if (errorText != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    errorText!,
                    style: TextStyle(fontSize: 12.5, color: c.confirm),
                  ),
                ],
                const SizedBox(height: 18),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed:
                          deleting ? null : () => Navigator.of(ctx).pop(false),
                      child: const Text('取消'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: c.confirm,
                        foregroundColor: Colors.white,
                      ),
                      onPressed: deleting ? null : submit,
                      child: deleting
                          ? const SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Text('确认删除'),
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

  if (deleted == true && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已删除「${machine.machineName}」')),
    );
  }
  return deleted == true;
}

/// 打开「添加设备」配对弹层（手机端底部毛玻璃抽屉，桌面端居中毛玻璃弹窗）。
Future<void> showAddDevicePairingDialog(
  BuildContext context,
  WidgetRef ref,
) async {
  await showQingyaAdaptiveSheet<void>(
    context: context,
    desktopMaxWidth: 540,
    builder: (_) => const _AddDevicePairingSheet(),
  );
}

enum _PairingOsTab { linux, windows }

class _AddDevicePairingSheet extends ConsumerStatefulWidget {
  const _AddDevicePairingSheet();

  @override
  ConsumerState<_AddDevicePairingSheet> createState() =>
      _AddDevicePairingSheetState();
}

class _AddDevicePairingSheetState
    extends ConsumerState<_AddDevicePairingSheet> {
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
    final conn = ref.read(activeConnectionProvider);
    if (conn.demoMode) {
      final exp = DateTime.now().add(const Duration(minutes: 10));
      setState(() {
        _loading = false;
        _info = PairingTokenInfo(
          token: 'pt_demo_preview_token',
          expiresAt: exp,
          ttlSeconds: 600,
          serverUrl: 'https://status.example.com',
          linuxCmd:
              "curl -fsSL 'https://status.example.com/api/v2/install.sh' | bash -s -- --server 'https://status.example.com' --pair-token 'pt_demo_preview_token' --from-server",
          windowsCmd:
              "\$s='https://status.example.com'; irm \"\$s/api/v2/install.ps1\" -OutFile \"\$env:TEMP\\qy-install.ps1\"; & \"\$env:TEMP\\qy-install.ps1\" -Server \$s -PairToken 'pt_demo_preview_token' -FromServer",
        );
        _remainingSec = 600;
      });
      _startTimer(exp);
      return;
    }
    if (conn.isLocalMode) {
      setState(() {
        _loading = false;
        _error = '本地单机模式暂不支持配对其他设备，如需多设备同步请在设置中切换联机服务端';
      });
      return;
    }
    if (!conn.canRequestApi) {
      setState(() {
        _loading = false;
        _error = '请先在设置中配置服务地址和密钥';
      });
      return;
    }
    try {
      final client = RestClient(
        baseUrl: conn.baseUrl,
        apiKey: conn.apiKey,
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
        _error = '生成失败：$e';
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

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 22),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '添加新设备',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
              ),
              if (_detectedNewMachine != null)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 9,
                    vertical: 3.5,
                  ),
                  decoration: BoxDecoration(
                    color: c.doneSoft,
                    borderRadius: BorderRadius.circular(QingyaRadius.pill),
                  ),
                  child: Text(
                    '已接入',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: c.done,
                    ),
                  ),
                )
              else if (_info != null)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 9,
                    vertical: 3.5,
                  ),
                  decoration: BoxDecoration(
                    color: expired ? c.confirmSoft : c.surfaceSubtle,
                    borderRadius: BorderRadius.circular(QingyaRadius.pill),
                  ),
                  child: Text(
                    expired ? '已过期' : '有效 ${_formatCountdown(_remainingSec)}',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: expired ? c.confirm : c.textSecondary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          if (_detectedNewMachine != null) ...[
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: c.doneSoft,
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
              ),
              child: Row(
                children: [
                  Icon(Icons.check_circle_rounded, size: 18, color: c.done),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Text(
                      '「${_detectedNewMachine!.machineName}」已成功上线',
                      style: TextStyle(
                        fontSize: 13,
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
            '在目标电脑终端粘贴运行下方命令即可完成安装和配对。',
            style: TextStyle(
              fontSize: 13,
              color: c.textSecondary,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 14),
          Align(
            alignment: Alignment.centerLeft,
            child: SegmentedToggle<_PairingOsTab>(
              value: _tab,
              options: const [
                (_PairingOsTab.linux, 'Linux / macOS'),
                (_PairingOsTab.windows, 'Windows'),
              ],
              onChanged: (v) => setState(() => _tab = v),
            ),
          ),
          const SizedBox(height: 14),
          if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 32),
              child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
            )
          else if (_error != null)
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: c.confirmSoft,
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
              ),
              child: Text(
                _error!,
                style: TextStyle(fontSize: 13, color: c.confirm),
              ),
            )
          else
            QingyaSharedAxisSwitcher(
              reverse: _tab == _PairingOsTab.linux,
              child: KeyedSubtree(
                key: ValueKey('pairing-cmd-${_tab.name}'),
                child: CodeSnippetBox(
                  code: cmdText,
                  copySuccessMessage: '已复制配对命令',
                ),
              ),
            ),
          const SizedBox(height: 18),
          Row(
            children: [
              TextButton(
                onPressed: _loading ? null : _generate,
                child: const Text('重新生成'),
              ),
              const Spacer(),
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                style: TextButton.styleFrom(foregroundColor: c.textSecondary),
                child: const Text('关闭'),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: (_loading || cmdText.isEmpty || expired)
                    ? null
                    : () async {
                        await Clipboard.setData(ClipboardData(text: cmdText));
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('已复制配对命令')),
                          );
                        }
                      },
                icon: const Icon(Icons.copy_rounded, size: 15),
                label: const Text('复制命令'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _RemoteUsageConfigDraft {
  const _RemoteUsageConfigDraft({
    required this.disabledAgents,
    required this.wslMode,
    required this.resetCursors,
    required this.usageEnabled,
    required this.reportIntervalSec,
    required this.usageIntervalSec,
    required this.usageDiscoverSec,
    required this.autostartEnabled,
  });

  final List<String> disabledAgents;
  final String wslMode;
  final bool resetCursors;
  final bool usageEnabled;
  final int reportIntervalSec;
  final int usageIntervalSec;
  final int usageDiscoverSec;
  final bool autostartEnabled;
}

class _RemoteUsageConfigSheet extends StatefulWidget {
  const _RemoteUsageConfigSheet({
    required this.machineName,
    required this.initial,
  });

  final String machineName;
  final MonitorUsageConfig initial;

  @override
  State<_RemoteUsageConfigSheet> createState() =>
      _RemoteUsageConfigSheetState();
}

class _RemoteUsageConfigSheetState extends State<_RemoteUsageConfigSheet> {
  late final Set<String> _disabled;
  late String _wslMode;
  late bool _usageEnabled;
  late bool _autostartEnabled;
  late final TextEditingController _reportCtrl;
  late final TextEditingController _usageCtrl;
  late final TextEditingController _discoverCtrl;
  bool _resetCursors = false;

  static const _wslModes = <(String, String)>[
    ('both', '本机与子系统双向'),
    ('native-only', '仅本机'),
    ('wsl-only', '仅 Linux 子系统'),
    ('wsl-first', '子系统优先'),
    ('native-first', '本机优先'),
  ];

  @override
  void initState() {
    super.initState();
    _disabled = {...widget.initial.usageDisabledAgents};
    _wslMode = widget.initial.usageWslMode.isEmpty
        ? 'both'
        : widget.initial.usageWslMode;
    _usageEnabled = widget.initial.usageEnabled;
    _autostartEnabled = widget.initial.autostartEnabled;
    _reportCtrl = TextEditingController(
      text: '${widget.initial.reportIntervalSec}',
    );
    _usageCtrl = TextEditingController(
      text: '${widget.initial.usageIntervalSec}',
    );
    _discoverCtrl = TextEditingController(
      text: '${widget.initial.usageDiscoverSec}',
    );
  }

  @override
  void dispose() {
    _reportCtrl.dispose();
    _usageCtrl.dispose();
    _discoverCtrl.dispose();
    super.dispose();
  }

  Widget _secondsField(
    String label,
    TextEditingController controller,
    String suffix,
  ) {
    return TextField(
      controller: controller,
      keyboardType: TextInputType.number,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      decoration: InputDecoration(labelText: label, suffixText: suffix),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final slugs = knownUsageAgentSlugs;
    final isWindows = widget.initial.os == 'windows';

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 22),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '采集设置 · ${widget.machineName}',
            style: TextStyle(
              fontSize: 16.5,
              fontWeight: FontWeight.w600,
              color: c.textPrimary,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '点选开启或停用对应代理的用量统计。',
            style: TextStyle(fontSize: 12.5, color: c.textSecondary),
          ),
          const SizedBox(height: 14),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('启用用量采集', style: TextStyle(fontSize: 13.5)),
            value: _usageEnabled,
            onChanged: (v) => setState(() => _usageEnabled = v),
          ),
          Row(
            children: [
              Expanded(child: _secondsField('状态上报', _reportCtrl, '秒')),
              const SizedBox(width: 8),
              Expanded(child: _secondsField('用量扫描', _usageCtrl, '秒')),
              const SizedBox(width: 8),
              Expanded(child: _secondsField('目录发现', _discoverCtrl, '秒')),
            ],
          ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final slug in slugs)
                FilterPill(
                  label: agentDisplayName(slug),
                  selected: !_disabled.contains(slug),
                  agent: slug,
                  dotColor: c.agentColor(slug),
                  onTap: () {
                    setState(() {
                      if (_disabled.contains(slug)) {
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
            const SizedBox(height: 16),
            Text(
              'Windows 扫描范围',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: c.textSecondary,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final (val, label) in _wslModes)
                  FilterPill(
                    label: label,
                    selected: _wslMode == val,
                    onTap: () => setState(() => _wslMode = val),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 12),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text(
              '保存后重新扫描历史日志',
              style: TextStyle(fontSize: 13.5),
            ),
            value: _resetCursors,
            onChanged: (v) => setState(() => _resetCursors = v),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('开机自动启动监测端', style: TextStyle(fontSize: 13.5)),
            value: _autostartEnabled,
            onChanged: (v) => setState(() => _autostartEnabled = v),
          ),
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                style: TextButton.styleFrom(foregroundColor: c.textSecondary),
                child: const Text('取消'),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: () {
                  final list = _disabled.toList()..sort();
                  Navigator.of(context).pop(
                    _RemoteUsageConfigDraft(
                      disabledAgents: list,
                      wslMode: _wslMode,
                      resetCursors: _resetCursors,
                      usageEnabled: _usageEnabled,
                      reportIntervalSec: int.tryParse(_reportCtrl.text) ?? 60,
                      usageIntervalSec: int.tryParse(_usageCtrl.text) ?? 30,
                      usageDiscoverSec: int.tryParse(_discoverCtrl.text) ?? 600,
                      autostartEnabled: _autostartEnabled,
                    ),
                  );
                },
                child: const Text('保存并应用'),
              ),
            ],
          ),
        ],
      ),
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

class _RemoteStatusConfigSheet extends StatefulWidget {
  const _RemoteStatusConfigSheet({
    required this.machineName,
    required this.initial,
  });

  final String machineName;
  final MonitorStatusConfig initial;

  @override
  State<_RemoteStatusConfigSheet> createState() =>
      _RemoteStatusConfigSheetState();
}

class _RemoteStatusConfigSheetState extends State<_RemoteStatusConfigSheet> {
  late final Map<String, String> _modes;
  late final Set<String> _installSet;
  late final Set<String> _uninstallSet;
  bool _onlyInstalled = true;
  bool _installAll = false;

  static const _modeOptions = <(String, String)>[
    ('auto', '自动'),
    ('hook', '实时事件'),
    ('file', '日志检测'),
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
    final detectedCount = widget.initial.agents
        .where((a) => a.installed || a.hookInstalled)
        .length;

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '状态接入 · ${widget.machineName}',
            style: TextStyle(
              fontSize: 16.5,
              fontWeight: FontWeight.w600,
              color: c.textPrimary,
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilterPill(
                label: '仅看已安装',
                count: detectedCount,
                selected: _onlyInstalled,
                onTap: () => setState(() => _onlyInstalled = !_onlyInstalled),
              ),
              FilterPill(
                label: '一键接入全部',
                selected: _installAll,
                onTap: () => setState(() => _installAll = !_installAll),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Divider(height: 1, color: c.divider),
          Expanded(
            child: ListView.separated(
              padding: const EdgeInsets.symmetric(vertical: 8),
              itemCount: visibleAgents.length,
              separatorBuilder: (_, __) => Divider(height: 1, color: c.divider),
              itemBuilder: (ctx, idx) {
                final a = visibleAgents[idx];
                final curMode = _modes[a.agent] ?? 'auto';
                final wantInstall = _installSet.contains(a.agent);
                final wantUninstall = _uninstallSet.contains(a.agent);

                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(child: AgentBadge(agent: a.agent)),
                          Text(
                            a.supportsHook
                                ? (a.hookInstalled ? '已接入' : '未接入')
                                : '自动支持',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                              color: a.hookInstalled
                                  ? c.done
                                  : c.textTertiary,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          SegmentedToggle<String>(
                            compact: true,
                            value: _modeOptions.any((e) => e.$1 == curMode)
                                ? curMode
                                : 'auto',
                            options: _modeOptions,
                            onChanged: (v) =>
                                setState(() => _modes[a.agent] = v),
                          ),
                          if (a.supportsHook)
                            if (!a.hookInstalled)
                              FilterPill(
                                label: wantInstall ? '待接入' : '接入',
                                selected: wantInstall,
                                onTap: () {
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
                              FilterPill(
                                label: wantUninstall ? '待移除' : '移除接入',
                                selected: wantUninstall,
                                dotColor: wantUninstall ? c.confirm : null,
                                onTap: () {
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
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                style: TextButton.styleFrom(foregroundColor: c.textSecondary),
                child: const Text('取消'),
              ),
              const SizedBox(width: 8),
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
                child: const Text('保存并应用'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _MobileWorkspaceJumpPill extends StatelessWidget {
  const _MobileWorkspaceJumpPill({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.pill),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
        decoration: BoxDecoration(
          color: c.surfaceSubtle,
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
          border: Border.all(color: c.hairline, width: 0.8),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 12.5, color: c.textSecondary),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: c.textPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
