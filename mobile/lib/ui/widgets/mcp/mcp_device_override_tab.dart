import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../domain/formatters.dart';
import '../../../domain/mcp_models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../empty_state.dart';
import 'mcp_common_widgets.dart';
import 'mcp_editors.dart';
import 'mcp_tool_override_sheet.dart';

/// Tab 3：单机覆写、本地托管进程休眠/唤醒与工具目录治理（含 Phase 2 别名/描述覆写与试跑）。
class McpDeviceOverrideTab extends ConsumerWidget {
  const McpDeviceOverrideTab({
    super.key,
    required this.state,
    required this.selectedMachineId,
    required this.onSelectMachine,
  });

  final McpGatewayState state;
  final String? selectedMachineId;
  final ValueChanged<String> onSelectMachine;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final desktopEdit = isMcpDesktopEditMode(context);
    final machines = state.machines;
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);

    if (machines.isEmpty) {
      return const DashboardCard(
        child: EmptyState(
          compact: true,
          icon: Icons.dns_outlined,
          title: '暂无可管理设备',
          subtitle: '请先在设备页接入一台监测端设备',
        ),
      );
    }

    final activeId = (selectedMachineId != null &&
            machines.any((m) => m.machineId == selectedMachineId))
        ? selectedMachineId!
        : machines.first.machineId;
    final overviewItem =
        machines.firstWhere((m) => m.machineId == activeId);
    final detail = state.detailFor(activeId);
    final override = detail?.override ??
        state.config?.overrideFor(activeId) ??
        MCPDeviceOverride(machineId: activeId);
    final upstreams = detail?.upstreams ?? const <MCPUpstreamRuntime>[];
    final settings = state.settings;
    final projects = state.config?.projects ?? const <MCPProject>[];
    final allTemplates = <MCPUpstreamTemplate>[
      ...(state.config?.upstreams ?? const <MCPUpstreamTemplate>[]),
      for (final p in projects) ...p.upstreams,
    ];
    final toolOverrides =
        state.config?.toolOverrides ?? const <MCPToolOverride>[];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        McpDeviceSelectorStrip(
          machines: machines,
          selectedMachineId: activeId,
          onSelect: onSelectMachine,
        ),
        const SizedBox(height: 12),
        if (overviewItem.summary.pendingSyncSessions > 0) ...[
          McpPendingSyncBanner(
            pendingSessions: overviewItem.summary.pendingSyncSessions,
            machineLabel: overviewItem.machineName,
            busy: state.busyHint != null,
            onFlush: () => unawaited(repo.flushPrefixCache(activeId)),
          ),
          const SizedBox(height: 12),
        ],
        // 1. 单机网关状态与休眠总控卡（移动端 & 桌面端均可开关、同步与全部休眠）
        DashboardCard(
          title: '单机网关控制 · ${overviewItem.machineName}',
          subtitle:
              '${overviewItem.summary.listenAddr.isNotEmpty ? overviewItem.summary.listenAddr : '127.0.0.1:${settings.defaultListenPort}'} · 内存 ${formatMemoryBytes(overviewItem.summary.totalMemoryBytes)} · 活跃会话 ${overviewItem.summary.activeSessions}',
          trailing: Switch.adaptive(
            value: overviewItem.summary.enabled,
            onChanged: state.busyHint != null
                ? null
                : (v) => unawaited(repo.toggleMachineGateway(activeId, v)),
          ),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              McpGatewayStatePill(state: overviewItem.summary.state),
              FilledButton.tonalIcon(
                onPressed: (!overviewItem.online || state.busyHint != null)
                    ? null
                    : () => unawaited(repo.syncMachineConfig(activeId)),
                icon: const Icon(Icons.sync_rounded, size: 15),
                label: const Text('拉取最新配置', style: TextStyle(fontSize: 12)),
              ),
              FilledButton.tonalIcon(
                onPressed: (!overviewItem.online || state.busyHint != null)
                    ? null
                    : () => unawaited(
                          repo.sleepAllServices(activeId).then((res) {
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    '已休眠 ${res?.sleptCount ?? 0} 个运行中托管服务',
                                  ),
                                ),
                              );
                            }
                          }),
                        ),
                icon: const Icon(Icons.bedtime_outlined, size: 15),
                label: const Text('全部休眠释放内存', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),

        // 2. 本机托管进程与上游运行态 + 工具目录（Phase 2 别名/描述覆写 & 试跑）
        DashboardCard(
          title: '上游运行态、休眠控制与工具目录（${upstreams.length}）',
          subtitle: '支持单服务唤醒/休眠、查看脱敏日志，点选任意工具可配置别名/精简描述与试跑',
          child: upstreams.isEmpty
              ? const EmptyState(
                  compact: true,
                  icon: Icons.memory_rounded,
                  title: '尚未加载到该设备的上游运行态',
                  subtitle: '设备在线并同步配置后，将实时展示每个服务的进程内存与工具列表',
                )
              : Column(
                  children: [
                    for (var i = 0; i < upstreams.length; i++) ...[
                      if (i > 0) Divider(height: 22, color: c.divider),
                      _UpstreamRuntimeCard(
                        machineId: activeId,
                        machineOnline: overviewItem.online,
                        runtime: upstreams[i],
                        toolNameBudget: settings.toolNameBudget,
                        existingOverrides: toolOverrides,
                        busy: state.busyHint != null,
                        onWake: () => unawaited(
                          repo.wakeService(activeId, upstreams[i].serviceId),
                        ),
                        onSleep: () => unawaited(
                          repo.sleepService(activeId, upstreams[i].serviceId),
                        ),
                        onProbe: () => unawaited(
                          repo
                              .testUpstream(activeId, upstreams[i].serviceId)
                              .then((res) {
                            if (context.mounted && res != null) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    res.ok
                                        ? '探测成功：${res.toolCount} 工具 · ~${res.estimatedTokens} tok'
                                        : '探测失败：${res.error}',
                                  ),
                                ),
                              );
                            }
                          }),
                        ),
                        onLogs: () => unawaited(
                          showMcpServiceLogsSheet(
                            context,
                            ref,
                            machineId: activeId,
                            serviceId: upstreams[i].serviceId,
                          ),
                        ),
                        onTapTool: (tool) => unawaited(
                          showMcpToolOverrideAndTestSheet(
                            context,
                            ref,
                            machineId: activeId,
                            serviceId: upstreams[i].serviceId,
                            upstreamId: upstreams[i].upstreamId,
                            tool: tool,
                            toolNameBudget: settings.toolNameBudget,
                            existingOverrides: toolOverrides,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
        ),
        const SizedBox(height: 14),

        // 3. 单机覆写配置（端口、项目路径映射、设备专属本地服务 — 桌面端可远程编辑任意机器含无界面 Linux）
        DashboardCard(
          title: '单机覆写与专属本地服务',
          subtitle: '支持远程编辑任意设备（含无界面 Linux 服务器）的端口、项目路径映射与本机服务',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (desktopEdit) ...[
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.tonalIcon(
                      onPressed: () async {
                        final next = await showMcpDeviceOverrideEditorSheet(
                          context,
                          machineName: overviewItem.machineName,
                          initial: override,
                          projects: projects,
                        );
                        if (next != null) {
                          await repo.upsertDeviceOverride(next);
                        }
                      },
                      icon: const Icon(Icons.edit_outlined, size: 15),
                      label: const Text('编辑单机覆写', style: TextStyle(fontSize: 12)),
                    ),
                    if (allTemplates.isNotEmpty)
                      FilledButton.tonalIcon(
                        onPressed: () async {
                          final res = await showMcpUpstreamOverrideEditorSheet(
                            context,
                            machineName: overviewItem.machineName,
                            baseTemplates: allTemplates,
                            existingOverrides: override.upstreamOverrides,
                          );
                          if (res == null) return;
                          final nextMap = Map<String, MCPUpstreamOverride>.from(
                            override.upstreamOverrides,
                          );
                          if (res.override == null) {
                            nextMap.remove(res.serviceId);
                          } else {
                            nextMap[res.serviceId] = res.override!;
                          }
                          await repo.upsertDeviceOverride(
                            override.copyWith(upstreamOverrides: nextMap),
                          );
                        },
                        icon: const Icon(Icons.tune_rounded, size: 15),
                        label: const Text('模板字段覆写', style: TextStyle(fontSize: 12)),
                      ),
                    FilledButton.tonalIcon(
                      onPressed: () async {
                        final local = await showMcpUpstreamEditorSheet(
                          context,
                          sheetTitle: '添加仅限 ${overviewItem.machineName} 的本地服务',
                        );
                        if (local != null) {
                          final nextLocals = [
                            for (final u in override.localUpstreams)
                              if (u.id != local.id) u,
                            local,
                          ];
                          await repo.upsertDeviceOverride(
                            override.copyWith(localUpstreams: nextLocals),
                          );
                        }
                      },
                      icon: const Icon(Icons.add_rounded, size: 15),
                      label: const Text('新增本机服务', style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
              ],
              if (!desktopEdit) ...[
                const McpDesktopOnlyHintCard(
                  compact: true,
                  subtitle: '单机路径映射、端口覆写与本机专属 stdio/脚本命令请在轻芽桌面端编辑配置。',
                ),
                const SizedBox(height: 12),
              ],
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  McpTagPill(
                    label:
                        '监听 ${override.listenHost.isNotEmpty ? override.listenHost : kMCPDefaultListenHost}:${override.listenPort ?? settings.defaultListenPort}',
                    color: c.textSecondary,
                    background: c.surfaceSubtle,
                    mono: true,
                  ),
                  McpTagPill(
                    label:
                        '服务键名 ${override.serverKey.isNotEmpty ? override.serverKey : settings.defaultServerKey}',
                    color: c.textSecondary,
                    background: c.surfaceSubtle,
                    mono: true,
                  ),
                  McpTagPill(
                    label: '${override.projectRoots.length} 个项目路径映射',
                    color: c.primary,
                    background: c.primarySoft,
                  ),
                  McpTagPill(
                    label: '${override.upstreamOverrides.length} 个模板字段覆写',
                    color: c.working,
                    background: c.workingSoft,
                  ),
                  McpTagPill(
                    label: '${override.localUpstreams.length} 个本机专属服务',
                    color: c.agentCodex,
                    background: c.agentCodexSoft,
                  ),
                ],
              ),
              if (override.projectRoots.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  '项目本机路径映射 (\${PROJECT_ROOT})',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.textSecondary,
                  ),
                ),
                const SizedBox(height: 6),
                for (final e in override.projectRoots.entries)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      '${e.key}  →  ${e.value}',
                      style: qingyaMonoStyle(
                        size: 11.5,
                        color: c.textPrimary,
                        tabular: false,
                      ),
                    ),
                  ),
              ],
              if (override.localUpstreams.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  '设备专属本地服务',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.textSecondary,
                  ),
                ),
                const SizedBox(height: 6),
                for (final u in override.localUpstreams)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${u.displayTitle} (${mcpTransportLabel(u.transport)}) · ${u.command} ${u.args.join(' ')}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: qingyaMonoStyle(
                              size: 11.5,
                              color: c.textPrimary,
                              tabular: false,
                            ),
                          ),
                        ),
                        if (desktopEdit)
                          IconButton(
                            tooltip: '移除本机服务',
                            onPressed: () => unawaited(
                              repo.upsertDeviceOverride(
                                override.copyWith(
                                  localUpstreams: override.localUpstreams
                                      .where((x) => x.id != u.id)
                                      .toList(),
                                ),
                              ),
                            ),
                            icon: Icon(
                              Icons.delete_outline_rounded,
                              size: 17,
                              color: c.confirm,
                            ),
                          ),
                      ],
                    ),
                  ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _UpstreamRuntimeCard extends StatefulWidget {
  const _UpstreamRuntimeCard({
    required this.machineId,
    required this.machineOnline,
    required this.runtime,
    required this.toolNameBudget,
    required this.existingOverrides,
    required this.busy,
    required this.onWake,
    required this.onSleep,
    required this.onProbe,
    required this.onLogs,
    required this.onTapTool,
  });

  final String machineId;
  final bool machineOnline;
  final MCPUpstreamRuntime runtime;
  final int toolNameBudget;
  final List<MCPToolOverride> existingOverrides;
  final bool busy;
  final VoidCallback onWake;
  final VoidCallback onSleep;
  final VoidCallback onProbe;
  final VoidCallback onLogs;
  final ValueChanged<MCPCatalogToolItem> onTapTool;

  @override
  State<_UpstreamRuntimeCard> createState() => _UpstreamRuntimeCardState();
}

class _UpstreamRuntimeCardState extends State<_UpstreamRuntimeCard> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final u = widget.runtime;
    final savedTokens = u.originalEstimatedTokens > u.estimatedTokens
        ? u.originalEstimatedTokens - u.estimatedTokens
        : 0;
    final isSleeping = u.lifecycle.state == kMCPLifecycleSleeping ||
        u.lifecycle.state == kMCPLifecycleStopped;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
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
                      Text(
                        u.displayTitle,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                      McpHealthPill(
                        health: u.health,
                        lifecycleState: u.lifecycle.state,
                      ),
                      McpTagPill(
                        label: mcpTransportLabel(u.transport),
                        color: c.textSecondary,
                        background: c.surfaceSubtle,
                        mono: true,
                      ),
                      if (u.localOnly)
                        McpTagPill(
                          label: '本机专属',
                          color: c.agentPi,
                          background: c.agentPiSoft,
                        ),
                      if (u.memoryBytes > 0)
                        McpTagPill(
                          label: 'RSS ${formatMemoryBytes(u.memoryBytes)}',
                          color: c.done,
                          background: c.doneSoft,
                          mono: true,
                        ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    [
                      u.serviceId,
                      '暴露 ${u.exposedTools}/${u.totalTools} 工具',
                      '~${formatTokens(u.estimatedTokens)} tok',
                      if (savedTokens > 0) '覆写已省 $savedTokens tok',
                      if (u.lifecycle.pid > 0) 'PID ${u.lifecycle.pid}',
                    ].join(' · '),
                    style: TextStyle(
                      fontSize: 11.5,
                      color: c.textTertiary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                  if (u.lastError.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      u.lastError,
                      style: TextStyle(fontSize: 11.5, color: c.confirm),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            if (u.supportsLifecycle && isSleeping)
              FilledButton.tonalIcon(
                onPressed: (!widget.machineOnline || widget.busy)
                    ? null
                    : widget.onWake,
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  minimumSize: const Size(0, 32),
                ),
                icon: const Icon(Icons.wb_sunny_outlined, size: 15),
                label: const Text('唤醒', style: TextStyle(fontSize: 12)),
              ),
            if (u.supportsLifecycle && !isSleeping)
              FilledButton.tonalIcon(
                onPressed: (!widget.machineOnline || widget.busy)
                    ? null
                    : widget.onSleep,
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  minimumSize: const Size(0, 32),
                ),
                icon: const Icon(Icons.bedtime_outlined, size: 15),
                label: const Text('休眠', style: TextStyle(fontSize: 12)),
              ),
            TextButton.icon(
              onPressed: (!widget.machineOnline || widget.busy)
                  ? null
                  : widget.onProbe,
              icon: const Icon(Icons.network_check_rounded, size: 15),
              label: const Text('探测刷新', style: TextStyle(fontSize: 12)),
            ),
            TextButton.icon(
              onPressed: (!widget.machineOnline || widget.busy)
                  ? null
                  : widget.onLogs,
              icon: const Icon(Icons.article_outlined, size: 15),
              label: const Text('运行日志', style: TextStyle(fontSize: 12)),
            ),
            if (u.tools.isNotEmpty)
              TextButton.icon(
                onPressed: () => setState(() => _expanded = !_expanded),
                icon: Icon(
                  _expanded
                      ? Icons.expand_less_rounded
                      : Icons.expand_more_rounded,
                  size: 16,
                ),
                label: Text(
                  _expanded ? '收起工具 (${u.tools.length})' : '工具覆写与试跑 (${u.tools.length})',
                  style: const TextStyle(fontSize: 12),
                ),
              ),
          ],
        ),
        if (_expanded && u.tools.isNotEmpty) ...[
          const SizedBox(height: 8),
          Container(
            decoration: BoxDecoration(
              color: c.surfaceSubtle,
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              border: Border.all(color: c.hairline),
            ),
            child: Column(
              children: [
                for (var i = 0; i < u.tools.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: c.divider),
                  InkWell(
                    onTap: () => widget.onTapTool(u.tools[i]),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      child: Row(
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
                                    Text(
                                      u.tools[i].exposedName,
                                      style: qingyaMonoStyle(
                                        size: 12,
                                        weight: FontWeight.w600,
                                        color: c.textPrimary,
                                        tabular: false,
                                      ),
                                    ),
                                    if (u.tools[i].overrideSource !=
                                            kMCPOverrideSourceUpstream &&
                                        u.tools[i].overrideSource.isNotEmpty)
                                      McpTagPill(
                                        label: u.tools[i].overrideSource ==
                                                kMCPOverrideSourceClient
                                            ? '客户端覆写'
                                            : '默认覆写',
                                        color: c.primary,
                                        background: c.primarySoft,
                                      ),
                                    McpTagPill(
                                      label:
                                          '${u.tools[i].exposedName.length}/${widget.toolNameBudget}',
                                      color: u.tools[i].exposedName.length >
                                              widget.toolNameBudget
                                          ? c.working
                                          : c.textTertiary,
                                      background: c.card,
                                      mono: true,
                                    ),
                                  ],
                                ),
                                if (u.tools[i].effectiveDescription.isNotEmpty) ...[
                                  const SizedBox(height: 3),
                                  Text(
                                    u.tools[i].effectiveDescription,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: c.textSecondary,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              Text(
                                '~${u.tools[i].estimatedTokens} tok',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: c.textSecondary,
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                              if (u.tools[i].savedTokens > 0)
                                Text(
                                  '省 ${u.tools[i].savedTokens}',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    color: c.done,
                                    fontFeatures: kTabularFigures,
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(width: 4),
                          Icon(
                            Icons.chevron_right_rounded,
                            size: 16,
                            color: c.textTertiary,
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ],
    );
  }
}
