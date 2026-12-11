import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/prefs/active_connection.dart';
import '../../../data/repo/mcp_repository.dart';
import '../../../data/repo/status_repository.dart';
import '../../../domain/mcp_models.dart';
import '../../../domain/mcp_service_catalog.dart';
import '../../../theme/qingya_theme.dart';
import '../common/agent_icon.dart';
import '../common/dashboard_card.dart';
import '../common/glass_surface.dart';
import '../empty_state.dart';
import 'mcp_client_dialogs.dart';
import 'mcp_common_widgets.dart';

/// Tab 2（客户端接入）：按当前选中设备展示等高响应式卡片网格 + 折叠式未安装列表。
class McpClientsTab extends ConsumerStatefulWidget {
  const McpClientsTab({
    super.key,
    required this.state,
    this.machine,
  });

  final McpGatewayState state;
  final MCPMachineOverviewItem? machine;

  @override
  ConsumerState<McpClientsTab> createState() => _McpClientsTabState();
}

class _McpClientsTabState extends ConsumerState<McpClientsTab> {
  String _lastHydrateMachineId = '';

  MCPMachineOverviewItem? _activeMachine() {
    if (widget.machine != null) return widget.machine;
    final all = collectKnownMcpMachines(
      widget.state,
      allowedMachineIds:
          ref.read(statusRepositoryProvider).authoritativeMachineIds,
    );
    return all.where((m) => m.online).firstOrNull ?? all.firstOrNull;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _ensureDeviceDetailLoaded();
    });
  }

  @override
  void didUpdateWidget(covariant McpClientsTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _ensureDeviceDetailLoaded();
    });
  }

  void _ensureDeviceDetailLoaded() {
    final target = _activeMachine();
    if (target == null) return;
    if (widget.state.machineDetails.containsKey(target.machineId)) return;
    if (_lastHydrateMachineId == target.machineId) return;
    _lastHydrateMachineId = target.machineId;
    unawaited(
      ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .loadMachineDetail(target.machineId, silent: true),
    );
  }

  @override
  Widget build(BuildContext context) {
    final desktopEdit = isMcpDesktopEditMode(context);
    final isLocalMode = ref.watch(
      activeConnectionProvider.select((c) => c.isLocalMode),
    );
    final target = _activeMachine();

    if (target == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _AgentRulesEntry(),
          const SizedBox(height: 12),
          DashboardCard(
            child: EmptyState(
              compact: true,
              icon: isLocalMode
                  ? Icons.computer_outlined
                  : Icons.devices_other_rounded,
              title: isLocalMode ? '正在等待本机接入' : '暂无可接入设备',
              subtitle: isLocalMode ? '本机服务就绪后即可检测并配置客户端' : '请先在设备页配对电脑',
            ),
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _AgentRulesEntry(),
        const SizedBox(height: 12),
        if (!desktopEdit) ...[
          const McpDesktopOnlyHintCard(
            compact: true,
            title: '客户端写入请在桌面端操作',
            subtitle: '手机端可查看接入状态与快照记录，修改客户端配置文件请在轻芽桌面端完成。',
          ),
          const SizedBox(height: 12),
        ],
        _MachineClientsSection(
          state: widget.state,
          machine: target,
          showDeviceHeader: false,
          desktopEdit: desktopEdit,
        ),
      ],
    );
  }
}

class _MachineClientsSection extends ConsumerWidget {
  const _MachineClientsSection({
    required this.state,
    required this.machine,
    required this.showDeviceHeader,
    required this.desktopEdit,
  });

  final McpGatewayState state;
  final MCPMachineOverviewItem machine;
  final bool showDeviceHeader;
  final bool desktopEdit;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final detail = state.detailFor(machine.machineId);
    final scan = state.scanResults[machine.machineId];
    final clients = (scan?.clients.isNotEmpty == true)
        ? scan!.clients
        : (detail?.clientStatuses ?? const <MCPClientSetupStatus>[]);
    final tokens = state.config?.entryTokens ?? const <MCPEntryToken>[];
    final defaultServerKey = detail?.override.serverKey.isNotEmpty == true
        ? detail!.override.serverKey
        : state.settings.defaultServerKey;

    final detected = clients.where((e) => e.configured || e.installed).toList()
      ..sort((a, b) {
        if (a.configured != b.configured) return a.configured ? -1 : 1;
        return a.title.compareTo(b.title);
      });
    final uninstalled =
        clients.where((e) => !e.configured && !e.installed).toList();
    final configuredCount = detected.where((e) => e.configured).length;
    final liveClientKinds = <String>{
      for (final s in detail?.activeSessions ?? const <MCPActiveSession>[])
        if (s.clientKind.trim().isNotEmpty) s.clientKind.trim().toLowerCase(),
    };
    final busy = state.busyHint != null;

    void openPreview(MCPClientSetupStatus item) {
      unawaited(
        showMcpClientPreviewApplyDialog(
          context,
          ref,
          machineId: machine.machineId,
          clientStatus: item,
          tokens: tokens,
          defaultServerKey: defaultServerKey,
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(2, 0, 2, 12),
          child: Row(
            children: [
              McpStatusDot(
                color: !machine.online
                    ? c.offline
                    : (configuredCount > 0 ? c.done : c.working),
                size: 7,
              ),
              const SizedBox(width: 7),
              if (showDeviceHeader) ...[
                Text(
                  machine.machineName,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(width: 8),
              ],
              Expanded(
                child: Text(
                  clients.isEmpty
                      ? '自动识别本机编程助手，一键写入并自动备份原文件'
                      : '已接入 $configuredCount 个 · 检测到 ${detected.length} 个已安装客户端',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                    color: c.textSecondary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              if (showDeviceHeader && desktopEdit) ...[
                const SizedBox(width: 8),
                McpSoftActionButton(
                  label: '重新检测',
                  icon: Icons.radar_rounded,
                  compact: true,
                  onTap: (!machine.online || busy)
                      ? null
                      : () => unawaited(repo.scanClients(machine.machineId)),
                ),
                const SizedBox(width: 6),
                McpSoftActionButton(
                  label: '快照回滚',
                  icon: Icons.history_rounded,
                  compact: true,
                  onTap: !machine.online
                      ? null
                      : () => unawaited(
                            showMcpSnapshotsSheet(
                              context,
                              ref,
                              machineId: machine.machineId,
                              machineName: machine.machineName,
                            ),
                          ),
                ),
              ] else if (!desktopEdit) ...[
                const SizedBox(width: 8),
                McpSoftActionButton(
                  label: '快照回滚',
                  icon: Icons.history_rounded,
                  compact: true,
                  onTap: !machine.online
                      ? null
                      : () => unawaited(
                            showMcpSnapshotsSheet(
                              context,
                              ref,
                              machineId: machine.machineId,
                              machineName: machine.machineName,
                            ),
                          ),
                ),
              ],
            ],
          ),
        ),
        if (clients.isEmpty)
          DashboardCard(
            child: EmptyState(
              compact: true,
              icon: Icons.radar_rounded,
              title: showDeviceHeader
                  ? '${machine.machineName} 尚未扫描客户端'
                  : '尚未扫描本机客户端',
              subtitle: desktopEdit
                  ? '点击「重新检测」即可自动识别本机已安装的编程助手与配置文件。'
                  : '暂无该设备的客户端探测结果，可在桌面端触发检测。',
              action: desktopEdit && machine.online
                  ? FilledButton.icon(
                      onPressed: busy
                          ? null
                          : () => unawaited(
                                repo.scanClients(machine.machineId),
                              ),
                      icon: const Icon(Icons.radar_rounded, size: 16),
                      label: const Text('重新检测'),
                    )
                  : null,
            ),
          )
        else ...[
          if (detected.isEmpty)
            const DashboardCard(
              child: EmptyState(
                compact: true,
                icon: Icons.cable_outlined,
                title: '暂未检测到已安装的客户端',
                subtitle: '可展开下方其他客户端列表手动配置目标路径。',
              ),
            )
          else
            _ClientCardGrid(
              items: detected,
              liveClientKinds: liveClientKinds,
              desktopEdit: desktopEdit,
              machineOnline: machine.online,
              onPreview: openPreview,
            ),
          if (uninstalled.isNotEmpty) ...[
            const SizedBox(height: 14),
            QingyaCollapsibleSection(
              title: showDeviceHeader
                  ? '${machine.machineName} 未检测到的其他客户端（${uninstalled.length}）'
                  : '未检测到的其他客户端（${uninstalled.length}）',
              child: _ClientCardGrid(
                items: uninstalled,
                liveClientKinds: liveClientKinds,
                desktopEdit: desktopEdit,
                machineOnline: machine.online,
                nested: true,
                onPreview: openPreview,
              ),
            ),
          ],
        ],
      ],
    );
  }
}

/// 等高响应式网格（与实时会话页一致，使用 IntrinsicHeight 消除同行卡片高低错落）。
class _ClientCardGrid extends StatelessWidget {
  const _ClientCardGrid({
    required this.items,
    required this.liveClientKinds,
    required this.desktopEdit,
    required this.machineOnline,
    required this.onPreview,
    this.nested = false,
  });

  final List<MCPClientSetupStatus> items;
  final Set<String> liveClientKinds;
  final bool desktopEdit;
  final bool machineOnline;
  final ValueChanged<MCPClientSetupStatus> onPreview;
  final bool nested;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final cols = constraints.maxWidth >= 960
            ? 3
            : (constraints.maxWidth >= 560 ? 2 : 1);
        final rowCount = (items.length + cols - 1) ~/ cols;

        if (cols == 1) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < items.length; i++) ...[
                if (i > 0) const SizedBox(height: 10),
                _ClientTile(
                  item: items[i],
                  liveConnected: liveClientKinds
                      .contains(items[i].client.trim().toLowerCase()),
                  desktopEdit: desktopEdit,
                  machineOnline: machineOnline,
                  nested: nested,
                  onPreview: () => onPreview(items[i]),
                ),
              ],
            ],
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var r = 0; r < rowCount; r++) ...[
              if (r > 0) const SizedBox(height: 12),
              IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var col = 0; col < cols; col++) ...[
                      if (col > 0) const SizedBox(width: 12),
                      Expanded(
                        child: r * cols + col < items.length
                            ? _ClientTile(
                                item: items[r * cols + col],
                                liveConnected: liveClientKinds.contains(
                                  items[r * cols + col]
                                      .client
                                      .trim()
                                      .toLowerCase(),
                                ),
                                desktopEdit: desktopEdit,
                                machineOnline: machineOnline,
                                nested: nested,
                                onPreview: () => onPreview(items[r * cols + col]),
                              )
                            : const SizedBox.shrink(),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}

class _ClientTile extends StatelessWidget {
  const _ClientTile({
    required this.item,
    required this.liveConnected,
    required this.desktopEdit,
    required this.machineOnline,
    required this.onPreview,
    this.nested = false,
  });

  final MCPClientSetupStatus item;
  final bool liveConnected;
  final bool desktopEdit;
  final bool machineOnline;
  final VoidCallback onPreview;
  final bool nested;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final dotColor = liveConnected || item.configured
        ? c.done
        : (item.installed ? c.primary : c.offline);
    final statusBg = liveConnected
        ? c.doneSoft
        : (item.configured
            ? c.doneSoft.withValues(alpha: 0.72)
            : (item.installed ? c.primarySoft : c.surfaceSubtle));
    final statusText = liveConnected
        ? '在线连接'
        : (item.configured ? '已接入' : (item.installed ? '待接入' : '未安装'));
    final agentSlug = mcpClientAgentSlug(item.client, fallbackName: item.title);
    final canAct = desktopEdit && machineOnline;

    final tileBody = Padding(
      padding: const EdgeInsets.all(15),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  AgentIcon(
                    agent: agentSlug,
                    size: 18,
                    framed: true,
                    frameSize: 34,
                    borderRadius: QingyaRadius.sm,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          item.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          item.format.toUpperCase(),
                          style: qingyaMonoStyle(
                            size: 10.5,
                            color: c.textTertiary,
                            tabular: false,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: statusBg,
                      borderRadius: BorderRadius.circular(QingyaRadius.pill),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        McpStatusDot(color: dotColor, size: 5.5),
                        const SizedBox(width: 5),
                        Text(
                          statusText,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: dotColor,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (item.defaultPath.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  item.defaultPath,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: qingyaMonoStyle(
                    size: 11.5,
                    color: c.textTertiary,
                    tabular: false,
                  ),
                ),
              ],
            ],
          ),
          if (desktopEdit) ...[
            const SizedBox(height: 12),
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  height: 0.7,
                  color: c.divider.withValues(alpha: 0.75),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    if (item.reusableOldMcps.isNotEmpty)
                      Expanded(
                        child: Text(
                          '含 ${item.reusableOldMcps.length} 项旧配置',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                            color: c.working,
                          ),
                        ),
                      )
                    else
                      const Spacer(),
                    McpSoftActionButton(
                      label: item.configured ? '更新配置' : '一键接入',
                      primary: !item.configured && item.installed,
                      compact: true,
                      onTap: canAct ? onPreview : null,
                    ),
                  ],
                ),
              ],
            ),
          ],
        ],
      ),
    );

    return QingyaTapScale(
      onTap: canAct ? onPreview : null,
      child: Container(
        decoration: BoxDecoration(
          color: nested
              ? c.surfaceSubtle.withValues(alpha: c.isDark ? 0.50 : 0.62)
              : c.card,
          borderRadius: BorderRadius.circular(QingyaRadius.md),
          border: Border.all(
            color: liveConnected
                ? c.done.withValues(alpha: c.isDark ? 0.42 : 0.34)
                : c.hairline,
          ),
          boxShadow: nested ? null : c.cardShadow,
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            hoverColor: c.surfaceSubtle.withValues(alpha: 0.42),
            onTap: canAct ? onPreview : null,
            child: Stack(
              children: [
                if (liveConnected && !nested)
                  Positioned(
                    left: 0,
                    top: 10,
                    bottom: 10,
                    child: Container(
                      width: 2.5,
                      decoration: BoxDecoration(
                        color: c.done.withValues(alpha: 0.85),
                        borderRadius: const BorderRadius.horizontal(
                          right: Radius.circular(3),
                        ),
                      ),
                    ),
                  ),
                tileBody,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 客户端接入页顶部的路由规则入口：复制规则片段贴进 AGENTS.md 使用。
class _AgentRulesEntry extends StatelessWidget {
  const _AgentRulesEntry();

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return DashboardCard(
      padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
      child: Row(
        children: [
          Icon(Icons.menu_book_rounded, size: 15, color: c.textTertiary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '按目录自动挂载项目；忽略 MCP 服务指令的客户端可复制规则片段贴入 AGENTS.md',
              style: TextStyle(fontSize: 12, color: c.textSecondary),
            ),
          ),
          const SizedBox(width: 8),
          McpSoftActionButton(
            label: '路由规则',
            icon: Icons.content_copy_rounded,
            compact: true,
            onTap: () => unawaited(showMcpAgentRulesSheet(context)),
          ),
        ],
      ),
    );
  }
}
