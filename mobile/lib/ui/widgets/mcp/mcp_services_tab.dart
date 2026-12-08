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
import 'mcp_import_wizard.dart';
import 'mcp_service_detail_sheet.dart';

enum _ServiceScopeFilter { all, shared, localOnly }

/// Tab 0（默认首页）：统一的「服务」列表。
/// 把全设备共享服务、本机专属服务、运行态、休眠控制合为一处；
/// 点开任意服务进入详情抽屉查看工具、试跑、本机覆写与日志。
class McpServicesTab extends ConsumerStatefulWidget {
  const McpServicesTab({
    super.key,
    required this.state,
    required this.machine,
    required this.onJumpToClients,
  });

  final McpGatewayState state;
  final MCPMachineOverviewItem? machine;
  final VoidCallback onJumpToClients;

  @override
  ConsumerState<McpServicesTab> createState() => _McpServicesTabState();
}

class _McpServicesTabState extends ConsumerState<McpServicesTab> {
  _ServiceScopeFilter _filter = _ServiceScopeFilter.all;
  bool _sessionsExpanded = false;

  Future<void> _openImportWizard(MCPMachineOverviewItem machine) async {
    final res = await showMcpImportWizardDialog(
      context,
      machineId: machine.machineId,
      machineName: machine.machineName,
    );
    if (!mounted || res == null) return;
    final parts = <String>[
      if (res.created > 0) '新增 ${res.created} 项',
      if (res.updated > 0) '更新 ${res.updated} 项',
      if (res.secretsCreated > 0) '保护 ${res.secretsCreated} 项密钥',
    ];
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          parts.isEmpty ? '已导入所选服务' : '导入完成：${parts.join('，')}',
        ),
      ),
    );
  }

  Future<void> _openCreateService(
    MCPMachineOverviewItem? machine,
    MCPMachineDetailResponse? detail,
  ) async {
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final tpl = await showMcpUpstreamEditorSheet(
      context,
      sheetTitle: '添加工具服务',
    );
    if (tpl == null) return;
    if (tpl.scope.isEmpty && machine != null && detail != null) {
      final list = [...detail.override.localUpstreams, tpl];
      await repo.upsertDeviceOverride(
        MCPDeviceOverride(
          machineId: detail.override.machineId,
          enabled: detail.override.enabled,
          listenHost: detail.override.listenHost,
          listenPort: detail.override.listenPort,
          serverKey: detail.override.serverKey,
          projectRoots: detail.override.projectRoots,
          upstreamOverrides: detail.override.upstreamOverrides,
          localUpstreams: list,
        ),
      );
    } else {
      await repo.upsertGlobalUpstream(tpl);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final desktopEdit = isMcpDesktopEditMode(context);
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final machine = widget.machine;
    final detail =
        machine == null ? null : widget.state.detailFor(machine.machineId);
    final summary = detail?.summary ?? machine?.summary;

    final globalUpstreams =
        widget.state.config?.upstreams ?? const <MCPUpstreamTemplate>[];
    final localUpstreams =
        detail?.override.localUpstreams ?? const <MCPUpstreamTemplate>[];
    final runtimes = detail?.upstreams ?? const <MCPUpstreamRuntime>[];
    final overridesMap = detail?.override.upstreamOverrides ??
        const <String, MCPUpstreamOverride>{};
    final activeSessions =
        detail?.activeSessions ?? const <MCPActiveSession>[];

    // 将全局共享服务 + 本机专属服务合并为统一条目（每项附带对应运行态）
    final runtimeByServiceId = <String, MCPUpstreamRuntime>{
      for (final r in runtimes) r.serviceId: r,
    };
    final runtimeByUpstreamId = <String, MCPUpstreamRuntime>{
      for (final r in runtimes) r.upstreamId: r,
    };

    final unified = <_UnifiedServiceItem>[
      for (final g in globalUpstreams)
        _UnifiedServiceItem(
          serviceId: g.serviceId,
          upstreamId: g.id,
          displayName: g.displayTitle,
          isLocalOnly: false,
          template: g,
          runtime:
              runtimeByServiceId[g.serviceId] ?? runtimeByUpstreamId[g.id],
          hasDeviceOverride: overridesMap.containsKey(g.serviceId),
        ),
      for (final l in localUpstreams)
        _UnifiedServiceItem(
          serviceId: 'local/${l.id}',
          upstreamId: l.id,
          displayName: l.displayTitle,
          isLocalOnly: true,
          template: l,
          runtime:
              runtimeByServiceId['local/${l.id}'] ?? runtimeByUpstreamId[l.id],
          hasDeviceOverride: false,
        ),
    ];

    // 若运行态里出现模板外条目（如项目级活跃服务），兜底补入展示
    final seenIds = {for (final u in unified) u.serviceId};
    for (final r in runtimes) {
      if (seenIds.contains(r.serviceId)) continue;
      unified.add(
        _UnifiedServiceItem(
          serviceId: r.serviceId,
          upstreamId: r.upstreamId,
          displayName: r.displayTitle,
          isLocalOnly: r.localOnly,
          runtime: r,
          hasDeviceOverride: overridesMap.containsKey(r.serviceId),
        ),
      );
    }

    final hasBothScopes = globalUpstreams.isNotEmpty && localUpstreams.isNotEmpty;
    final visibleServices = switch (_filter) {
      _ServiceScopeFilter.shared =>
        unified.where((e) => !e.isLocalOnly).toList(),
      _ServiceScopeFilter.localOnly =>
        unified.where((e) => e.isLocalOnly).toList(),
      _ServiceScopeFilter.all => unified,
    };

    final configuredClients = (detail?.clientStatuses ?? const [])
        .where((e) => e.configured)
        .length;
    final showOnboarding = unified.isEmpty ||
        (detail != null &&
            detail.clientStatuses.isNotEmpty &&
            configuredClients == 0);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!desktopEdit) ...[
          const McpDesktopOnlyHintCard(
            compact: true,
            title: '手机端为快捷控台',
            subtitle: '可开关服务、休眠唤醒与查看状态；一键导入、新建服务与接入客户端请在桌面端操作。',
          ),
          const SizedBox(height: 12),
        ],

        // 1. 顶部精简状态与主行动区（不再拆成多张指标大卡片）
        if (machine != null && summary != null) ...[
          _DeviceActionStrip(
            machine: machine,
            summary: summary,
            serviceCount: unified.length,
            desktopEdit: desktopEdit,
            busy: widget.state.busyHint != null,
            onImport: () => unawaited(_openImportWizard(machine)),
            onAddService: () => unawaited(_openCreateService(machine, detail)),
            onSleepAll: () => unawaited(repo.sleepAllServices(machine.machineId)),
          ),
          const SizedBox(height: 12),
        ],

        // 2. 待更新对话提示（仅存在待生效对话时显示）
        if (machine != null &&
            summary != null &&
            summary.pendingSyncSessions > 0) ...[
          McpPendingSyncBanner(
            pendingSessions: summary.pendingSyncSessions,
            machineLabel: machine.machineName,
            busy: widget.state.busyHint != null,
            onFlush: () => unawaited(repo.flushPrefixCache(machine.machineId)),
          ),
          const SizedBox(height: 12),
        ],

        // 3. 轻引导条（仅在空服务或尚未接入任何客户端时出现）
        if (showOnboarding && machine != null) ...[
          _QuickStartGuide(
            hasServices: unified.isNotEmpty,
            hasConfiguredClients: configuredClients > 0,
            desktopEdit: desktopEdit,
            machineOnline: machine.online,
            onTapImport: () => unawaited(_openImportWizard(machine)),
            onTapClients: widget.onJumpToClients,
          ),
          const SizedBox(height: 12),
        ],

        // 4. 统一服务列表（共享 + 本机合并为一处）
        DashboardCard(
          title: '工具服务（${visibleServices.length}）',
          subtitle: '点击任意服务可查看工具列表、试跑、日志与本机覆写',
          trailing: (hasBothScopes && desktopEdit)
              ? SegmentedToggle<_ServiceScopeFilter>(
                  compact: true,
                  value: _filter,
                  options: const [
                    (_ServiceScopeFilter.all, '全部'),
                    (_ServiceScopeFilter.shared, '共享'),
                    (_ServiceScopeFilter.localOnly, '仅本机'),
                  ],
                  onChanged: (v) => setState(() => _filter = v),
                )
              : null,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (hasBothScopes && !desktopEdit) ...[
                Align(
                  alignment: Alignment.centerLeft,
                  child: SegmentedToggle<_ServiceScopeFilter>(
                    compact: true,
                    value: _filter,
                    options: const [
                      (_ServiceScopeFilter.all, '全部'),
                      (_ServiceScopeFilter.shared, '共享'),
                      (_ServiceScopeFilter.localOnly, '仅本机'),
                    ],
                    onChanged: (v) => setState(() => _filter = v),
                  ),
                ),
                const SizedBox(height: 10),
              ],
              if (visibleServices.isEmpty)
                EmptyState(
                  compact: true,
                  icon: Icons.extension_outlined,
                  title: '还没有配置工具服务',
                  subtitle: desktopEdit && machine != null
                      ? '直接点上方「一键导入」收拢本机已有配置，或手动添加新服务。'
                      : '在轻芽桌面端导入或添加服务后，将自动同步到这里。',
                )
              else
                Column(
                  children: [
                    for (var i = 0; i < visibleServices.length; i++) ...[
                      if (i > 0) Divider(height: 1, color: c.divider),
                      _UnifiedServiceRow(
                        item: visibleServices[i],
                        machine: machine,
                        busy: widget.state.busyHint != null,
                        onOpenDetail: machine == null
                            ? null
                            : () => unawaited(
                                  showMcpServiceDetailSheet(
                                    context,
                                    machineId: machine.machineId,
                                    machineName: machine.machineName,
                                    serviceId: visibleServices[i].serviceId,
                                    upstreamId: visibleServices[i].upstreamId,
                                    isLocalOnly: visibleServices[i].isLocalOnly,
                                    machineOnline: machine.online,
                                  ),
                                ),
                        onToggleEnabled: (enabled) {
                          final item = visibleServices[i];
                          if (item.isLocalOnly &&
                              machine != null &&
                              detail != null &&
                              item.template != null) {
                            final nextList = [
                              for (final u in detail.override.localUpstreams)
                                u.id == item.upstreamId
                                    ? MCPUpstreamTemplate(
                                        id: u.id,
                                        scope: u.scope,
                                        title: u.title,
                                        description: u.description,
                                        icon: u.icon,
                                        transport: u.transport,
                                        command: u.command,
                                        args: u.args,
                                        env: u.env,
                                        cwd: u.cwd,
                                        url: u.url,
                                        headers: u.headers,
                                        shareScope: u.shareScope,
                                        tools: u.tools,
                                        agents: u.agents,
                                        startupTimeoutSec: u.startupTimeoutSec,
                                        enabled: enabled,
                                        sleepPolicy: u.sleepPolicy,
                                        idleSleepSec: u.idleSleepSec,
                                        managed: u.managed,
                                        updatedAt: u.updatedAt,
                                      )
                                    : u,
                            ];
                            unawaited(
                              repo.upsertDeviceOverride(
                                MCPDeviceOverride(
                                  machineId: detail.override.machineId,
                                  enabled: detail.override.enabled,
                                  listenHost: detail.override.listenHost,
                                  listenPort: detail.override.listenPort,
                                  serverKey: detail.override.serverKey,
                                  projectRoots: detail.override.projectRoots,
                                  upstreamOverrides:
                                      detail.override.upstreamOverrides,
                                  localUpstreams: nextList,
                                ),
                              ),
                            );
                          } else if (item.template != null) {
                            unawaited(
                              repo.toggleGlobalUpstream(
                                item.template!,
                                enabled,
                              ),
                            );
                          }
                        },
                        onWake: machine == null
                            ? null
                            : () => unawaited(
                                  repo.wakeService(
                                    machine.machineId,
                                    visibleServices[i].serviceId,
                                  ),
                                ),
                        onSleep: machine == null
                            ? null
                            : () => unawaited(
                                  repo.sleepService(
                                    machine.machineId,
                                    visibleServices[i].serviceId,
                                  ),
                                ),
                      ),
                    ],
                  ],
                ),
            ],
          ),
        ),

        // 5. 活跃对话轻量折叠条（仅当存在活跃对话时展示，不喧宾夺主）
        if (activeSessions.isNotEmpty) ...[
          const SizedBox(height: 12),
          Container(
            decoration: BoxDecoration(
              color: c.card,
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(color: c.hairline),
            ),
            child: Column(
              children: [
                InkWell(
                  borderRadius: BorderRadius.circular(QingyaRadius.md),
                  onTap: () =>
                      setState(() => _sessionsExpanded = !_sessionsExpanded),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 11,
                    ),
                    child: Row(
                      children: [
                        McpStatusDot(color: c.primary),
                        const SizedBox(width: 9),
                        Expanded(
                          child: Text(
                            '当前有 ${activeSessions.length} 个活跃对话正连接此网关',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                              color: c.textPrimary,
                            ),
                          ),
                        ),
                        Icon(
                          _sessionsExpanded
                              ? Icons.expand_less_rounded
                              : Icons.expand_more_rounded,
                          size: 18,
                          color: c.textTertiary,
                        ),
                      ],
                    ),
                  ),
                ),
                if (_sessionsExpanded) ...[
                  Divider(height: 1, color: c.divider),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                    child: Column(
                      children: [
                        for (var i = 0; i < activeSessions.length; i++) ...[
                          if (i > 0) Divider(height: 12, color: c.divider),
                          Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      activeSessions[i].clientName.isNotEmpty
                                          ? activeSessions[i].clientName
                                          : mcpClientDisplayName(
                                              activeSessions[i].clientKind,
                                            ),
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        color: c.textPrimary,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      [
                                        if (activeSessions[i]
                                            .projectId
                                            .isNotEmpty)
                                          '项目 ${activeSessions[i].projectId}',
                                        '${activeSessions[i].toolCount} 个工具',
                                        if (activeSessions[i].pendingSync)
                                          '待同步更新',
                                      ].join(' · '),
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: activeSessions[i].pendingSync
                                            ? c.working
                                            : c.textTertiary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              if (activeSessions[i].pendingSync &&
                                  machine != null)
                                TextButton(
                                  onPressed: () => unawaited(
                                    repo.flushPrefixCache(
                                      machine.machineId,
                                      sessionIds: [
                                        activeSessions[i].sessionId,
                                      ],
                                    ),
                                  ),
                                  child: const Text(
                                    '更新',
                                    style: TextStyle(fontSize: 12),
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ],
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

class _DeviceActionStrip extends StatelessWidget {
  const _DeviceActionStrip({
    required this.machine,
    required this.summary,
    required this.serviceCount,
    required this.desktopEdit,
    required this.busy,
    required this.onImport,
    required this.onAddService,
    required this.onSleepAll,
  });

  final MCPMachineOverviewItem machine;
  final MCPMachineSummary summary;
  final int serviceCount;
  final bool desktopEdit;
  final bool busy;
  final VoidCallback onImport;
  final VoidCallback onAddService;
  final VoidCallback onSleepAll;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final stateColor = !machine.online
        ? c.offline
        : (summary.isRunning
            ? c.done
            : (summary.hasPortConflict ? c.confirm : c.working));
    final stateText =
        !machine.online ? '设备离线' : mcpGatewayStateLabel(summary.state);

    final metrics = <String>[
      if (summary.listenAddr.isNotEmpty && summary.isRunning)
        summary.listenAddr,
      '$serviceCount 个服务',
      if (summary.exposedTools > 0)
        '${summary.exposedTools} 工具 (~${formatTokens(summary.estimatedTokens)})',
      if (summary.totalMemoryBytes > 0)
        '内存 ${formatMemoryBytes(summary.totalMemoryBytes)}',
    ];

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(color: c.hairline),
        boxShadow: c.cardShadow,
      ),
      child: Wrap(
        spacing: 14,
        runSpacing: 12,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  McpStatusDot(color: stateColor, size: 8.5),
                  const SizedBox(width: 8),
                  Text(
                    stateText,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w700,
                      color: c.textPrimary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                metrics.join(' · '),
                style: TextStyle(
                  fontSize: 12.5,
                  color: c.textSecondary,
                  fontFeatures: kTabularFigures,
                ),
              ),
              if (summary.lastError.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  summary.lastError,
                  style: TextStyle(fontSize: 12, color: c.confirm),
                ),
              ],
            ],
          ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (machine.online && summary.runningUpstreams > 0)
                OutlinedButton.icon(
                  onPressed: busy ? null : onSleepAll,
                  icon: const Icon(Icons.bedtime_outlined, size: 15),
                  label: const Text('全部休眠', style: TextStyle(fontSize: 12.5)),
                ),
              if (desktopEdit) ...[
                OutlinedButton.icon(
                  onPressed: busy ? null : onAddService,
                  icon: const Icon(Icons.add_rounded, size: 16),
                  label: const Text('添加服务', style: TextStyle(fontSize: 12.5)),
                ),
                FilledButton.icon(
                  onPressed: (!machine.online || busy) ? null : onImport,
                  icon: const Icon(Icons.auto_fix_high_rounded, size: 15),
                  label: const Text('一键导入', style: TextStyle(fontSize: 12.5)),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

class _QuickStartGuide extends StatelessWidget {
  const _QuickStartGuide({
    required this.hasServices,
    required this.hasConfiguredClients,
    required this.desktopEdit,
    required this.machineOnline,
    required this.onTapImport,
    required this.onTapClients,
  });

  final bool hasServices;
  final bool hasConfiguredClients;
  final bool desktopEdit;
  final bool machineOnline;
  final VoidCallback onTapImport;
  final VoidCallback onTapClients;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: c.primarySoft.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(color: c.primary.withValues(alpha: 0.18)),
      ),
      child: Wrap(
        spacing: 18,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          _step(
            c,
            done: hasServices,
            num: '1',
            label: '一键导入本机已有工具',
            onTap: (desktopEdit && machineOnline) ? onTapImport : null,
          ),
          Icon(Icons.chevron_right_rounded, size: 16, color: c.textTertiary),
          _step(
            c,
            done: hasConfiguredClients,
            num: '2',
            label: '接入常用客户端',
            onTap: onTapClients,
          ),
          Icon(Icons.chevron_right_rounded, size: 16, color: c.textTertiary),
          _step(
            c,
            done: hasServices && hasConfiguredClients,
            num: '3',
            label: '多设备自动同步使用',
            onTap: null,
          ),
        ],
      ),
    );
  }

  Widget _step(
    QingyaPalette c, {
    required bool done,
    required String num,
    required String label,
    required VoidCallback? onTap,
  }) {
    final content = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 20,
          height: 20,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: done ? c.done : c.primary,
            shape: BoxShape.circle,
          ),
          child: done
              ? Icon(Icons.check_rounded, size: 13, color: c.card)
              : Text(
                  num,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: c.card,
                  ),
                ),
        ),
        const SizedBox(width: 7),
        Text(
          label,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: done ? FontWeight.w400 : FontWeight.w600,
            color: done ? c.textSecondary : c.textPrimary,
            decoration: done ? TextDecoration.lineThrough : null,
          ),
        ),
      ],
    );
    if (onTap == null) return content;
    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.xs),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: content,
      ),
    );
  }
}

class _UnifiedServiceItem {
  const _UnifiedServiceItem({
    required this.serviceId,
    required this.upstreamId,
    required this.displayName,
    required this.isLocalOnly,
    this.template,
    this.runtime,
    this.hasDeviceOverride = false,
  });

  final String serviceId;
  final String upstreamId;
  final String displayName;
  final bool isLocalOnly;
  final MCPUpstreamTemplate? template;
  final MCPUpstreamRuntime? runtime;
  final bool hasDeviceOverride;
}

class _UnifiedServiceRow extends StatelessWidget {
  const _UnifiedServiceRow({
    required this.item,
    required this.machine,
    required this.busy,
    required this.onOpenDetail,
    required this.onToggleEnabled,
    required this.onWake,
    required this.onSleep,
  });

  final _UnifiedServiceItem item;
  final MCPMachineOverviewItem? machine;
  final bool busy;
  final VoidCallback? onOpenDetail;
  final ValueChanged<bool> onToggleEnabled;
  final VoidCallback? onWake;
  final VoidCallback? onSleep;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final runtime = item.runtime;
    final tpl = item.template;
    final enabled = tpl?.enabled ?? runtime?.enabled ?? true;
    final transport = tpl?.transport ?? runtime?.transport ?? '';

    final dotColor = !enabled
        ? c.offline
        : (runtime == null
            ? c.done
            : switch (runtime.status) {
                kMCPLifecycleRunning => c.done,
                kMCPLifecycleSleeping || kMCPLifecycleStarting => c.working,
                kMCPLifecycleFailed => c.confirm,
                _ => c.offline,
              });

    final kindText = transport == kMCPTransportStdio ? '本机命令' : '远程服务';
    final stateText = !enabled
        ? '已停用'
        : (runtime != null ? mcpLifecycleStateLabel(runtime.status) : '就绪');
    final subtitleParts = <String>[
      kindText,
      stateText,
      if (runtime != null && runtime.exposedTools > 0)
        '${runtime.exposedTools} 个工具',
      if (runtime != null && runtime.memoryBytes > 0)
        formatMemoryBytes(runtime.memoryBytes),
      if (item.hasDeviceOverride) '已设本机覆写',
    ];

    final online = machine?.online == true;
    final canWake = online &&
        enabled &&
        runtime != null &&
        runtime.supportsLifecycle &&
        (runtime.status == kMCPLifecycleSleeping ||
            runtime.status == kMCPLifecycleStopped);
    final canSleep = online &&
        enabled &&
        runtime != null &&
        runtime.supportsLifecycle &&
        runtime.status == kMCPLifecycleRunning;

    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.sm),
      onTap: onOpenDetail,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 12),
        child: Row(
          children: [
            McpStatusDot(color: dotColor, size: 8.5),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          item.displayName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: enabled ? c.textPrimary : c.textTertiary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        item.isLocalOnly ? '仅此设备' : '全设备共享',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: item.isLocalOnly
                              ? c.device
                              : c.textTertiary,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    runtime?.lastError.isNotEmpty == true
                        ? runtime!.lastError
                        : subtitleParts.join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: runtime?.lastError.isNotEmpty == true
                          ? c.confirm
                          : c.textTertiary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ],
              ),
            ),
            if (canWake && onWake != null)
              IconButton(
                tooltip: '唤醒服务',
                onPressed: busy ? null : onWake,
                icon: Icon(Icons.play_arrow_rounded, size: 19, color: c.primary),
              ),
            if (canSleep && onSleep != null)
              IconButton(
                tooltip: '暂停休眠',
                onPressed: busy ? null : onSleep,
                icon: Icon(
                  Icons.bedtime_outlined,
                  size: 18,
                  color: c.textSecondary,
                ),
              ),
            if (tpl != null)
              Switch.adaptive(
                value: enabled,
                onChanged: busy ? null : onToggleEnabled,
              ),
            Icon(Icons.chevron_right_rounded, size: 18, color: c.textTertiary),
          ],
        ),
      ),
    );
  }
}
