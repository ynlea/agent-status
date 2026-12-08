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
import 'mcp_service_detail_sheet.dart';

enum _ServiceScopeFilter { all, shared, localOnly }

/// Tab 0（默认首页）：采用轻芽统一 MetricStrip + FilterPill + 表格式 DashboardCard。
class McpServicesTab extends ConsumerStatefulWidget {
  const McpServicesTab({
    super.key,
    required this.state,
    required this.machine,
    required this.onJumpToClients,
    this.onOpenImport,
  });

  final McpGatewayState state;
  final MCPMachineOverviewItem? machine;
  final VoidCallback onJumpToClients;
  final VoidCallback? onOpenImport;

  @override
  ConsumerState<McpServicesTab> createState() => _McpServicesTabState();
}

class _McpServicesTabState extends ConsumerState<McpServicesTab> {
  _ServiceScopeFilter _filter = _ServiceScopeFilter.all;
  bool _sessionsExpanded = false;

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

    final runtimeByServiceId = <String, MCPUpstreamRuntime>{
      for (final r in runtimes) r.serviceId: r,
    };
    final runtimeByUpstreamId = <String, MCPUpstreamRuntime>{
      for (final r in runtimes) r.upstreamId: r,
    };

    // 与后端 ResolveEffectiveConfig 保持完全一致的 service_id 去重合并规则：
    // 全局模板 -> 本机专属服务（同 service_id 覆盖模板）-> 兜底补入运行态独有条目（如项目级活跃服务）。
    final unifiedById = <String, _UnifiedServiceItem>{};
    final orderedIds = <String>[];
    void putUnified(_UnifiedServiceItem item) {
      if (!unifiedById.containsKey(item.serviceId)) {
        orderedIds.add(item.serviceId);
      }
      unifiedById[item.serviceId] = item;
    }

    for (final g in globalUpstreams) {
      putUnified(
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
      );
    }
    for (final l in localUpstreams) {
      final sid = l.serviceId;
      putUnified(
        _UnifiedServiceItem(
          serviceId: sid,
          upstreamId: l.id,
          displayName: l.displayTitle,
          isLocalOnly: true,
          template: l,
          runtime: runtimeByServiceId[sid] ?? runtimeByUpstreamId[l.id],
          hasDeviceOverride: false,
        ),
      );
    }
    for (final r in runtimes) {
      if (unifiedById.containsKey(r.serviceId)) continue;
      putUnified(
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
    final unified = [for (final id in orderedIds) unifiedById[id]!];

    final sharedCount = unified.where((e) => !e.isLocalOnly).length;
    final localCount = unified.where((e) => e.isLocalOnly).length;
    final hasBothScopes = sharedCount > 0 && localCount > 0;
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
    final busy = widget.state.busyHint != null;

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

        // 1. 与全站完全一致的一体化 MetricStrip 指标带
        if (machine != null && summary != null) ...[
          _buildMetricStrip(c, machine, summary, unified.length, busy, repo),
          if (summary.lastError.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: c.confirmSoft,
                borderRadius: BorderRadius.circular(QingyaRadius.md),
              ),
              child: Row(
                children: [
                  Icon(Icons.error_outline_rounded, size: 16, color: c.confirm),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      summary.lastError,
                      style: TextStyle(fontSize: 12.5, color: c.confirm),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 14),
        ],

        // 2. 待更新对话提示（仅存在待生效对话时出现）
        if (machine != null &&
            summary != null &&
            summary.pendingSyncSessions > 0) ...[
          McpPendingSyncBanner(
            pendingSessions: summary.pendingSyncSessions,
            machineLabel: machine.machineName,
            busy: busy,
            onFlush: () => unawaited(repo.flushPrefixCache(machine.machineId)),
          ),
          const SizedBox(height: 14),
        ],

        // 3. 克制的中性 3 步引导条（仅空服务或未接入客户端时显示）
        if (showOnboarding && machine != null) ...[
          _QuickStartGuide(
            hasServices: unified.isNotEmpty,
            hasConfiguredClients: configuredClients > 0,
            desktopEdit: desktopEdit,
            machineOnline: machine.online,
            onTapImport: widget.onOpenImport,
            onTapClients: widget.onJumpToClients,
          ),
          const SizedBox(height: 14),
        ],

        // 4. 统一工具服务表（对齐 devices_page.dart 桌面表头 + 柔和筛选）
        DashboardCard(
          title: '工具服务（${visibleServices.length}）',
          subtitle: '点选任意服务可查看工具列表、试跑、本机覆写与日志',
          trailing: (machine != null &&
                  machine.online &&
                  summary != null &&
                  summary.runningUpstreams > 0)
              ? McpSoftActionButton(
                  label: '全部休眠',
                  icon: Icons.bedtime_outlined,
                  compact: true,
                  onTap: busy
                      ? null
                      : () => unawaited(repo.sleepAllServices(machine.machineId)),
                )
              : null,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (hasBothScopes) ...[
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilterPill(
                      label: '全部',
                      count: unified.length,
                      selected: _filter == _ServiceScopeFilter.all,
                      onTap: () =>
                          setState(() => _filter = _ServiceScopeFilter.all),
                    ),
                    FilterPill(
                      label: '全设备共享',
                      count: sharedCount,
                      selected: _filter == _ServiceScopeFilter.shared,
                      onTap: () =>
                          setState(() => _filter = _ServiceScopeFilter.shared),
                    ),
                    FilterPill(
                      label: '仅此设备',
                      count: localCount,
                      dotColor: c.device,
                      selected: _filter == _ServiceScopeFilter.localOnly,
                      onTap: () => setState(
                        () => _filter = _ServiceScopeFilter.localOnly,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
              ],
              if (visibleServices.isEmpty)
                EmptyState(
                  compact: true,
                  icon: Icons.extension_outlined,
                  title: '还没有配置工具服务',
                  subtitle: desktopEdit && machine != null
                      ? '点右上角「一键导入」收拢本机已有配置，或点「添加服务」手动新增。'
                      : '在轻芽桌面端导入或添加服务后，将自动同步到这里。',
                )
              else ...[
                if (desktopEdit)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                    child: Row(
                      children: [
                        Expanded(
                          flex: 5,
                          child: Text(
                            '服务',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w500,
                              color: c.textTertiary,
                            ),
                          ),
                        ),
                        SizedBox(
                          width: 96,
                          child: Text(
                            '归属',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w500,
                              color: c.textTertiary,
                            ),
                          ),
                        ),
                        SizedBox(
                          width: 140,
                          child: Text(
                            '状态与工具',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w500,
                              color: c.textTertiary,
                            ),
                          ),
                        ),
                        SizedBox(
                          width: 72,
                          child: Text(
                            '内存',
                            textAlign: TextAlign.right,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w500,
                              color: c.textTertiary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 120),
                      ],
                    ),
                  ),
                if (desktopEdit) Divider(height: 1, color: c.divider),
                for (var i = 0; i < visibleServices.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: c.divider),
                  _UnifiedServiceRow(
                    item: visibleServices[i],
                    machine: machine,
                    wide: desktopEdit,
                    busy: busy,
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
                          repo.toggleGlobalUpstream(item.template!, enabled),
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
            ],
          ),
        ),

        // 5. 活跃对话轻量折叠条
        if (activeSessions.isNotEmpty) ...[
          const SizedBox(height: 14),
          Container(
            decoration: BoxDecoration(
              color: c.card,
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(color: c.hairline),
              boxShadow: c.cardShadow,
            ),
            child: Column(
              children: [
                InkWell(
                  borderRadius: BorderRadius.circular(QingyaRadius.md),
                  onTap: () =>
                      setState(() => _sessionsExpanded = !_sessionsExpanded),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    child: Row(
                      children: [
                        McpStatusDot(color: c.primary),
                        const SizedBox(width: 10),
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
                      horizontal: 16,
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
                                McpSoftActionButton(
                                  label: '更新',
                                  compact: true,
                                  onTap: () => unawaited(
                                    repo.flushPrefixCache(
                                      machine.machineId,
                                      sessionIds: [
                                        activeSessions[i].sessionId,
                                      ],
                                    ),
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

  Widget _buildMetricStrip(
    QingyaPalette c,
    MCPMachineOverviewItem machine,
    MCPMachineSummary summary,
    int serviceCount,
    bool busy,
    McpGatewayRepository repo,
  ) {
    final stateColor = !machine.online
        ? c.offline
        : (summary.isRunning
            ? c.done
            : (summary.hasPortConflict ? c.confirm : c.working));
    final stateText =
        !machine.online ? '离线' : mcpGatewayStateLabel(summary.state);

    return MetricStrip(
      items: [
        MetricStripItem(
          label: '网关状态',
          value: stateText,
          accent: stateColor,
          subtext: summary.listenAddr.isNotEmpty
              ? summary.listenAddr
              : '配置 v${summary.configVersion}',
        ),
        MetricStripItem(
          label: '工具服务',
          value: '$serviceCount',
          subtext:
              '${summary.runningUpstreams} 运行 · ${summary.sleepingUpstreams} 休眠',
        ),
        MetricStripItem(
          label: '暴露工具',
          value: '${summary.exposedTools}',
          subtext: summary.estimatedTokens > 0
              ? '约 ~${formatTokens(summary.estimatedTokens)} 词元'
              : '暂无工具目录',
        ),
        MetricStripItem(
          label: '进程内存',
          value: summary.totalMemoryBytes > 0
              ? formatMemoryBytes(summary.totalMemoryBytes)
              : '0 B',
          subtext: summary.activeSessions > 0
              ? '${summary.activeSessions} 个活跃对话'
              : '当前空闲',
        ),
      ],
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
  final VoidCallback? onTapImport;
  final VoidCallback onTapClients;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(color: c.hairline),
      ),
      child: Wrap(
        spacing: 16,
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
          Icon(Icons.chevron_right_rounded, size: 15, color: c.textTertiary),
          _step(
            c,
            done: hasConfiguredClients,
            num: '2',
            label: '接入常用客户端',
            onTap: onTapClients,
          ),
          Icon(Icons.chevron_right_rounded, size: 15, color: c.textTertiary),
          _step(
            c,
            done: hasServices && hasConfiguredClients,
            num: '3',
            label: '多设备同步使用',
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
            color: done ? c.doneSoft : c.surfaceSubtle,
            shape: BoxShape.circle,
            border: Border.all(
              color: done ? c.done.withValues(alpha: 0.4) : c.hairline,
            ),
          ),
          child: done
              ? Icon(Icons.check_rounded, size: 13, color: c.done)
              : Text(
                  num,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: c.textSecondary,
                  ),
                ),
        ),
        const SizedBox(width: 7),
        Text(
          label,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: done ? FontWeight.w400 : FontWeight.w600,
            color: done ? c.textTertiary : c.textPrimary,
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
    required this.wide,
    required this.busy,
    required this.onOpenDetail,
    required this.onToggleEnabled,
    required this.onWake,
    required this.onSleep,
  });

  final _UnifiedServiceItem item;
  final MCPMachineOverviewItem? machine;
  final bool wide;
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

    final trailingControls = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (canWake && onWake != null)
          IconButton(
            tooltip: '唤醒服务',
            visualDensity: VisualDensity.compact,
            onPressed: busy ? null : onWake,
            icon: Icon(Icons.play_arrow_rounded, size: 18, color: c.primary),
          ),
        if (canSleep && onSleep != null)
          IconButton(
            tooltip: '暂停休眠',
            visualDensity: VisualDensity.compact,
            onPressed: busy ? null : onSleep,
            icon: Icon(
              Icons.bedtime_outlined,
              size: 17,
              color: c.textSecondary,
            ),
          ),
        if (tpl != null)
          Switch.adaptive(
            value: enabled,
            onChanged: busy ? null : onToggleEnabled,
          ),
        Icon(Icons.chevron_right_rounded, size: 17, color: c.textTertiary),
      ],
    );

    if (wide) {
      return InkWell(
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        onTap: onOpenDetail,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 11),
          child: Row(
            children: [
              Expanded(
                flex: 5,
                child: Row(
                  children: [
                    McpStatusDot(color: dotColor),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: enabled ? c.textPrimary : c.textTertiary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            runtime?.lastError.isNotEmpty == true
                                ? runtime!.lastError
                                : '$kindText${item.hasDeviceOverride ? ' · 已设本机覆写' : ''}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: runtime?.lastError.isNotEmpty == true
                                  ? c.confirm
                                  : c.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              SizedBox(
                width: 96,
                child: Text(
                  item.isLocalOnly ? '仅此设备' : '全设备共享',
                  style: TextStyle(
                    fontSize: 12,
                    color: item.isLocalOnly ? c.device : c.textSecondary,
                  ),
                ),
              ),
              SizedBox(
                width: 140,
                child: Text(
                  runtime != null && runtime.exposedTools > 0
                      ? '$stateText · ${runtime.exposedTools} 工具'
                      : stateText,
                  style: TextStyle(
                    fontSize: 12,
                    color: c.textSecondary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              SizedBox(
                width: 72,
                child: Text(
                  runtime != null && runtime.memoryBytes > 0
                      ? formatMemoryBytes(runtime.memoryBytes)
                      : '—',
                  textAlign: TextAlign.right,
                  style: qingyaMonoStyle(size: 12, color: c.textTertiary),
                ),
              ),
              SizedBox(
                width: 120,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: trailingControls,
                ),
              ),
            ],
          ),
        ),
      );
    }

    final mobileSubtitle = <String>[
      item.isLocalOnly ? '仅此设备' : '共享',
      stateText,
      if (runtime != null && runtime.exposedTools > 0)
        '${runtime.exposedTools} 工具',
      if (runtime != null && runtime.memoryBytes > 0)
        formatMemoryBytes(runtime.memoryBytes),
    ];

    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.sm),
      onTap: onOpenDetail,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 11),
        child: Row(
          children: [
            McpStatusDot(color: dotColor),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: enabled ? c.textPrimary : c.textTertiary,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    runtime?.lastError.isNotEmpty == true
                        ? runtime!.lastError
                        : mobileSubtitle.join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: runtime?.lastError.isNotEmpty == true
                          ? c.confirm
                          : c.textTertiary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ],
              ),
            ),
            trailingControls,
          ],
        ),
      ),
    );
  }
}
