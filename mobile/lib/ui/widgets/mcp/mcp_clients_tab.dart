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

/// Tab 4：16 类客户端探测扫描、旧配置预览导入（远程->全局 / 本地->单机覆写可调）、一键接入与快照回滚。
class McpClientsTab extends ConsumerStatefulWidget {
  const McpClientsTab({
    super.key,
    required this.state,
    required this.selectedMachineId,
    required this.onSelectMachine,
  });

  final McpGatewayState state;
  final String? selectedMachineId;
  final ValueChanged<String> onSelectMachine;

  @override
  ConsumerState<McpClientsTab> createState() => _McpClientsTabState();
}

class _McpClientsTabState extends ConsumerState<McpClientsTab> {
  final Map<String, bool> _selectedCandidates = {};
  final Map<String, String> _candidateTargets = {};
  bool _extractSecrets = true;
  bool _overwriteExisting = false;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final desktopEdit = isMcpDesktopEditMode(context);
    final machines = widget.state.machines;
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);

    if (machines.isEmpty) {
      return const DashboardCard(
        child: EmptyState(
          compact: true,
          icon: Icons.devices_other_rounded,
          title: '暂无可接入设备',
          subtitle: '请先在设备页配对电脑',
        ),
      );
    }

    final activeId = (widget.selectedMachineId != null &&
            machines.any((m) => m.machineId == widget.selectedMachineId))
        ? widget.selectedMachineId!
        : machines.first.machineId;
    final machine = machines.firstWhere((m) => m.machineId == activeId);
    final detail = widget.state.detailFor(activeId);
    final scan = widget.state.scanResults[activeId];
    final clients = (scan?.clients.isNotEmpty == true)
        ? scan!.clients
        : (detail?.clientStatuses ?? const <MCPClientSetupStatus>[]);
    final candidates = scan?.candidates ?? const <MCPImportCandidate>[];
    final tokens = widget.state.config?.entryTokens ?? const <MCPEntryToken>[];
    final defaultServerKey = detail?.override.serverKey.isNotEmpty == true
        ? detail!.override.serverKey
        : widget.state.settings.defaultServerKey;

    // 为扫描到的候选项初始化默认选择与目标层级（远程默认 global，本地默认 device_override）
    for (final cand in candidates) {
      _selectedCandidates.putIfAbsent(cand.id, () => cand.skippedReason.isEmpty);
      _candidateTargets.putIfAbsent(
        cand.id,
        () => cand.defaultTarget.isNotEmpty
            ? cand.defaultTarget
            : (cand.isRemote
                ? kMCPImportTargetGlobal
                : kMCPImportTargetDeviceOverride),
      );
    }

    final configuredCount = clients.where((e) => e.configured).length;
    final installedCount = clients.where((e) => e.installed).length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        McpDeviceSelectorStrip(
          machines: machines,
          selectedMachineId: activeId,
          onSelect: widget.onSelectMachine,
        ),
        const SizedBox(height: 12),
        if (!desktopEdit) ...[
          const McpDesktopOnlyHintCard(
            subtitle: '扫描导入现有 MCP 配置、差异预览写入客户端文件及快照回滚请在轻芽桌面端操作。',
          ),
          const SizedBox(height: 12),
        ],
        DashboardCard(
          title: '16 类预设客户端一键接入 · ${machine.machineName}',
          subtitle: clients.isEmpty
              ? '点击扫描探测本机 16 类客户端（JSON / JSONC / TOML）与可导入旧 MCP 配置'
              : '已安装 $installedCount 类 · 已接入网关 $configuredCount 类 · 默认服务键名 $defaultServerKey',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (desktopEdit)
                    FilledButton.tonalIcon(
                      onPressed: (!machine.online || widget.state.busyHint != null)
                          ? null
                          : () => unawaited(repo.scanClients(activeId)),
                      icon: const Icon(Icons.radar_rounded, size: 15),
                      label: const Text('扫描 16 类客户端', style: TextStyle(fontSize: 12)),
                    ),
                  FilledButton.tonalIcon(
                    onPressed: !machine.online
                        ? null
                        : () => unawaited(
                              showMcpSnapshotsSheet(
                                context,
                                ref,
                                machineId: activeId,
                                machineName: machine.machineName,
                              ),
                            ),
                    icon: const Icon(Icons.history_rounded, size: 15),
                    label: const Text('快照回滚', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (clients.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Text(
                    desktopEdit
                        ? '点击上方「扫描 16 类客户端」即可探测 Claude Code、Codex、Cursor、Antigravity、Windsurf、VS Code 等配置。'
                        : '暂无该设备的缓存客户端探测状态，可在轻芽桌面端扫描并一键写入。',
                    style: TextStyle(fontSize: 12.5, color: c.textTertiary),
                  ),
                )
              else
                LayoutBuilder(
                  builder: (context, constraints) {
                    final cols = constraints.maxWidth >= 900
                        ? 3
                        : (constraints.maxWidth >= 560 ? 2 : 1);
                    final itemW =
                        (constraints.maxWidth - (cols - 1) * 10) / cols;
                    return Wrap(
                      spacing: 10,
                      runSpacing: 10,
                      children: [
                        for (final item in clients)
                          SizedBox(
                            width: itemW,
                            child: _ClientStatusTile(
                              item: item,
                              desktopEdit: desktopEdit,
                              machineOnline: machine.online,
                              onPreviewApply: () => unawaited(
                                showMcpClientPreviewApplyDialog(
                                  context,
                                  ref,
                                  machineId: activeId,
                                  clientStatus: item,
                                  tokens: tokens,
                                  defaultServerKey: defaultServerKey,
                                ),
                              ),
                            ),
                          ),
                      ],
                    );
                  },
                ),
            ],
          ),
        ),
        if (candidates.isNotEmpty) ...[
          const SizedBox(height: 14),
          DashboardCard(
            title: '扫描发现的可导入旧 MCP 配置（${candidates.length}）',
            subtitle: '远程服务默认导入全局模板，本地服务默认导入单机覆写，导入前可逐项调整目标层级',
            trailing: desktopEdit
                ? FilledButton.icon(
                    onPressed: widget.state.busyHint != null
                        ? null
                        : () => unawaited(_importSelected(activeId, candidates)),
                    icon: const Icon(Icons.download_done_rounded, size: 16),
                    label: const Text('导入选中项', style: TextStyle(fontSize: 12)),
                  )
                : null,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (desktopEdit) ...[
                  Wrap(
                    spacing: 16,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Checkbox(
                            value: _extractSecrets,
                            onChanged: (v) =>
                                setState(() => _extractSecrets = v ?? true),
                          ),
                          const Text(
                            '自动抽离敏感凭据至加密密钥库',
                            style: TextStyle(fontSize: 12.5),
                          ),
                        ],
                      ),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Checkbox(
                            value: _overwriteExisting,
                            onChanged: (v) =>
                                setState(() => _overwriteExisting = v ?? false),
                          ),
                          const Text(
                            '覆盖同名已有服务',
                            style: TextStyle(fontSize: 12.5),
                          ),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                ],
                for (var i = 0; i < candidates.length; i++) ...[
                  if (i > 0) Divider(height: 16, color: c.divider),
                  _ImportCandidateRow(
                    candidate: candidates[i],
                    desktopEdit: desktopEdit,
                    checked: _selectedCandidates[candidates[i].id] ?? false,
                    target: _candidateTargets[candidates[i].id] ??
                        candidates[i].defaultTarget,
                    onCheckedChanged: (v) => setState(
                      () => _selectedCandidates[candidates[i].id] = v,
                    ),
                    onTargetChanged: (t) => setState(
                      () => _candidateTargets[candidates[i].id] = t,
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

  Future<void> _importSelected(
    String machineId,
    List<MCPImportCandidate> candidates,
  ) async {
    final selections = <MCPImportSelection>[
      for (final c in candidates)
        if (_selectedCandidates[c.id] == true && c.skippedReason.isEmpty)
          MCPImportSelection(
            candidateId: c.id,
            sourceClient: c.sourceClient,
            sourcePath: c.sourcePath,
            rawName: c.rawName,
            target: _candidateTargets[c.id] ?? c.defaultTarget,
            upstreamId: c.suggestedId,
            overwrite: _overwriteExisting,
            extractSecrets: _extractSecrets,
          ),
    ];
    if (selections.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先勾选至少一项待导入服务')),
      );
      return;
    }
    final res = await ref
        .read(mcpGatewayRepositoryProvider.notifier)
        .importCandidates(machineId, selections);
    if (!mounted || res == null) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '导入完成：新增 ${res.created} / 更新 ${res.updated} / 抽离密钥 ${res.secretsCreated}',
        ),
      ),
    );
  }
}

class _ClientStatusTile extends StatelessWidget {
  const _ClientStatusTile({
    required this.item,
    required this.desktopEdit,
    required this.machineOnline,
    required this.onPreviewApply,
  });

  final MCPClientSetupStatus item;
  final bool desktopEdit;
  final bool machineOnline;
  final VoidCallback onPreviewApply;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.surfaceSubtle.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        border: Border.all(
          color: item.configured
              ? c.done.withValues(alpha: 0.32)
              : c.hairline,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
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
              McpTagPill(
                label: item.format.toUpperCase(),
                color: c.textTertiary,
                background: c.card,
                mono: true,
              ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              McpTagPill(
                label: item.configured
                    ? '已接入 (${item.serverKey.isEmpty ? kMCPDefaultServerKey : item.serverKey})'
                    : (item.installed ? '已安装未接入' : '未检测到'),
                color: item.configured
                    ? c.done
                    : (item.installed ? c.primary : c.textTertiary),
                background: item.configured
                    ? c.doneSoft
                    : (item.installed ? c.primarySoft : c.card),
              ),
              if (item.reusableOldMcps.isNotEmpty)
                McpTagPill(
                  label: '${item.reusableOldMcps.length} 项旧配置',
                  color: c.working,
                  background: c.workingSoft,
                ),
            ],
          ),
          if (item.defaultPath.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              item.defaultPath,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: qingyaMonoStyle(size: 10.5, color: c.textTertiary),
            ),
          ],
          if (desktopEdit) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton.tonal(
                onPressed: machineOnline ? onPreviewApply : null,
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  minimumSize: const Size(0, 30),
                ),
                child: Text(
                  item.configured ? '预览更新' : '预览并接入',
                  style: const TextStyle(fontSize: 11.5),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _ImportCandidateRow extends StatelessWidget {
  const _ImportCandidateRow({
    required this.candidate,
    required this.desktopEdit,
    required this.checked,
    required this.target,
    required this.onCheckedChanged,
    required this.onTargetChanged,
  });

  final MCPImportCandidate candidate;
  final bool desktopEdit;
  final bool checked;
  final String target;
  final ValueChanged<bool> onCheckedChanged;
  final ValueChanged<String> onTargetChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (desktopEdit)
          Checkbox(
            value: checked,
            onChanged: candidate.skippedReason.isNotEmpty
                ? null
                : (v) => onCheckedChanged(v ?? false),
          ),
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
                    candidate.rawName,
                    style: qingyaMonoStyle(
                      size: 13,
                      weight: FontWeight.w600,
                      color: c.textPrimary,
                      tabular: false,
                    ),
                  ),
                  McpTagPill(
                    label: mcpClientDisplayName(candidate.sourceClient),
                    color: c.textSecondary,
                    background: c.surfaceSubtle,
                  ),
                  McpTagPill(
                    label: mcpTransportLabel(candidate.transport),
                    color: candidate.isRemote ? c.primary : c.agentCodex,
                    background: candidate.isRemote
                        ? c.primarySoft
                        : c.agentCodexSoft,
                    mono: true,
                  ),
                  if (candidate.detectedSecrets.isNotEmpty)
                    McpTagPill(
                      label: '检出 ${candidate.detectedSecrets.length} 个凭据键',
                      color: c.working,
                      background: c.workingSoft,
                      icon: Icons.key_rounded,
                    ),
                ],
              ),
              const SizedBox(height: 3),
              Text(
                candidate.sourcePath,
                style: qingyaMonoStyle(size: 11, color: c.textTertiary),
              ),
              if (desktopEdit) ...[
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  children: [
                    ChoiceChip(
                      label: const Text('全局模板 (global)', style: TextStyle(fontSize: 11.5)),
                      selected: target == kMCPImportTargetGlobal,
                      onSelected: (_) => onTargetChanged(kMCPImportTargetGlobal),
                    ),
                    ChoiceChip(
                      label: const Text('单机覆写 (local)', style: TextStyle(fontSize: 11.5)),
                      selected: target == kMCPImportTargetDeviceOverride,
                      onSelected: (_) =>
                          onTargetChanged(kMCPImportTargetDeviceOverride),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
