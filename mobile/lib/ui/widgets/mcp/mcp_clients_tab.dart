import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../domain/mcp_models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../empty_state.dart';
import 'mcp_client_dialogs.dart';
import 'mcp_common_widgets.dart';
import 'mcp_import_wizard.dart';

/// Tab 1：客户端一键接入与快照回滚。
/// 已安装/已接入的客户端置顶清晰展示，未检测到的默认折叠，不铺满整屏。
class McpClientsTab extends ConsumerStatefulWidget {
  const McpClientsTab({
    super.key,
    required this.state,
    required this.machine,
  });

  final McpGatewayState state;
  final MCPMachineOverviewItem? machine;

  @override
  ConsumerState<McpClientsTab> createState() => _McpClientsTabState();
}

class _McpClientsTabState extends ConsumerState<McpClientsTab> {
  bool _showUninstalled = false;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final desktopEdit = isMcpDesktopEditMode(context);
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final machine = widget.machine;

    if (machine == null) {
      return const DashboardCard(
        child: EmptyState(
          compact: true,
          icon: Icons.devices_other_rounded,
          title: '暂无可接入设备',
          subtitle: '请先在设备页配对电脑',
        ),
      );
    }

    final detail = widget.state.detailFor(machine.machineId);
    final scan = widget.state.scanResults[machine.machineId];
    final clients = (scan?.clients.isNotEmpty == true)
        ? scan!.clients
        : (detail?.clientStatuses ?? const <MCPClientSetupStatus>[]);
    final tokens = widget.state.config?.entryTokens ?? const <MCPEntryToken>[];
    final defaultServerKey = detail?.override.serverKey.isNotEmpty == true
        ? detail!.override.serverKey
        : widget.state.settings.defaultServerKey;

    final detected =
        clients.where((e) => e.configured || e.installed).toList()
          ..sort((a, b) {
            if (a.configured != b.configured) return a.configured ? -1 : 1;
            return a.title.compareTo(b.title);
          });
    final uninstalled =
        clients.where((e) => !e.configured && !e.installed).toList();
    final configuredCount = detected.where((e) => e.configured).length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!desktopEdit) ...[
          const McpDesktopOnlyHintCard(
            compact: true,
            title: '客户端写入请在桌面端操作',
            subtitle: '手机端可查看接入状态与快照记录，修改客户端配置文件请在轻芽桌面端完成。',
          ),
          const SizedBox(height: 12),
        ],
        DashboardCard(
          title: '本机客户端接入',
          subtitle: clients.isEmpty
              ? '自动识别本机已安装的编程助手，一键写入网关配置并保留原文件备份'
              : '已接入 $configuredCount 个 · 检测到 ${detected.length} 个已安装客户端',
          trailing: Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              if (desktopEdit)
                OutlinedButton.icon(
                  onPressed: (!machine.online || widget.state.busyHint != null)
                      ? null
                      : () async {
                          final res = await showMcpImportWizardDialog(
                            context,
                            machineId: machine.machineId,
                            machineName: machine.machineName,
                          );
                          if (!context.mounted || res == null) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                '导入完成：新增 ${res.created} 项，更新 ${res.updated} 项',
                              ),
                            ),
                          );
                        },
                  icon: const Icon(Icons.auto_fix_high_rounded, size: 15),
                  label: const Text('导入旧配置', style: TextStyle(fontSize: 12)),
                ),
              if (desktopEdit)
                FilledButton.tonalIcon(
                  onPressed: (!machine.online || widget.state.busyHint != null)
                      ? null
                      : () => unawaited(repo.scanClients(machine.machineId)),
                  icon: const Icon(Icons.radar_rounded, size: 15),
                  label: const Text('重新检测', style: TextStyle(fontSize: 12)),
                ),
              OutlinedButton.icon(
                onPressed: !machine.online
                    ? null
                    : () => unawaited(
                          showMcpSnapshotsSheet(
                            context,
                            ref,
                            machineId: machine.machineId,
                            machineName: machine.machineName,
                          ),
                        ),
                icon: const Icon(Icons.history_rounded, size: 15),
                label: const Text('快照回滚', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
          child: clients.isEmpty
              ? Padding(
                  padding: const EdgeInsets.symmetric(vertical: 20),
                  child: Column(
                    children: [
                      Text(
                        desktopEdit
                            ? '点击右上角「重新检测」即可自动识别本机已安装的客户端。'
                            : '暂无该设备的客户端探测结果，可在桌面端触发检测。',
                        style: TextStyle(fontSize: 13, color: c.textTertiary),
                      ),
                    ],
                  ),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (detected.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        child: Text(
                          '暂未检测到已安装的客户端，可展开下方完整列表手动配置路径。',
                          style: TextStyle(fontSize: 13, color: c.textTertiary),
                        ),
                      )
                    else
                      _ClientCardGrid(
                        items: detected,
                        desktopEdit: desktopEdit,
                        machineOnline: machine.online,
                        onPreview: (item) => unawaited(
                          showMcpClientPreviewApplyDialog(
                            context,
                            ref,
                            machineId: machine.machineId,
                            clientStatus: item,
                            tokens: tokens,
                            defaultServerKey: defaultServerKey,
                          ),
                        ),
                      ),
                    if (uninstalled.isNotEmpty) ...[
                      const SizedBox(height: 14),
                      Divider(height: 1, color: c.divider),
                      InkWell(
                        borderRadius: BorderRadius.circular(QingyaRadius.sm),
                        onTap: () => setState(
                          () => _showUninstalled = !_showUninstalled,
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          child: Row(
                            children: [
                              Text(
                                '未检测到的其他客户端（${uninstalled.length}）',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: c.textTertiary,
                                ),
                              ),
                              const Spacer(),
                              Icon(
                                _showUninstalled
                                    ? Icons.expand_less_rounded
                                    : Icons.expand_more_rounded,
                                size: 18,
                                color: c.textTertiary,
                              ),
                            ],
                          ),
                        ),
                      ),
                      if (_showUninstalled) ...[
                        const SizedBox(height: 6),
                        _ClientCardGrid(
                          items: uninstalled,
                          desktopEdit: desktopEdit,
                          machineOnline: machine.online,
                          onPreview: (item) => unawaited(
                            showMcpClientPreviewApplyDialog(
                              context,
                              ref,
                              machineId: machine.machineId,
                              clientStatus: item,
                              tokens: tokens,
                              defaultServerKey: defaultServerKey,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ],
                ),
        ),
      ],
    );
  }
}

class _ClientCardGrid extends StatelessWidget {
  const _ClientCardGrid({
    required this.items,
    required this.desktopEdit,
    required this.machineOnline,
    required this.onPreview,
  });

  final List<MCPClientSetupStatus> items;
  final bool desktopEdit;
  final bool machineOnline;
  final ValueChanged<MCPClientSetupStatus> onPreview;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final cols = constraints.maxWidth >= 900
            ? 3
            : (constraints.maxWidth >= 560 ? 2 : 1);
        final itemW = (constraints.maxWidth - (cols - 1) * 10) / cols;
        return Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            for (final item in items)
              SizedBox(
                width: itemW,
                child: _ClientTile(
                  item: item,
                  desktopEdit: desktopEdit,
                  machineOnline: machineOnline,
                  onPreview: () => onPreview(item),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _ClientTile extends StatelessWidget {
  const _ClientTile({
    required this.item,
    required this.desktopEdit,
    required this.machineOnline,
    required this.onPreview,
  });

  final MCPClientSetupStatus item;
  final bool desktopEdit;
  final bool machineOnline;
  final VoidCallback onPreview;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final dotColor = item.configured
        ? c.done
        : (item.installed ? c.primary : c.offline);
    final statusText = item.configured
        ? '已接入'
        : (item.installed ? '待接入' : '未安装');

    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: c.surfaceSubtle.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        border: Border.all(
          color: item.configured
              ? c.done.withValues(alpha: 0.28)
              : c.hairline,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              McpStatusDot(color: dotColor),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  item.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
              ),
              Text(
                statusText,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w500,
                  color: dotColor,
                ),
              ),
            ],
          ),
          if (item.defaultPath.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              item.defaultPath,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: qingyaMonoStyle(size: 11, color: c.textTertiary),
            ),
          ],
          if (desktopEdit) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                if (item.reusableOldMcps.isNotEmpty)
                  Expanded(
                    child: Text(
                      '含 ${item.reusableOldMcps.length} 项旧配置',
                      style: TextStyle(fontSize: 11.5, color: c.working),
                    ),
                  )
                else
                  const Spacer(),
                item.configured
                    ? OutlinedButton(
                        onPressed: machineOnline ? onPreview : null,
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                          minimumSize: const Size(0, 30),
                        ),
                        child: const Text(
                          '更新配置',
                          style: TextStyle(fontSize: 12),
                        ),
                      )
                    : FilledButton.tonal(
                        onPressed: machineOnline ? onPreview : null,
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                          minimumSize: const Size(0, 30),
                        ),
                        child: const Text(
                          '一键接入',
                          style: TextStyle(fontSize: 12),
                        ),
                      ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
