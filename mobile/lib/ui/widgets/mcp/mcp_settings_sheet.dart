import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../domain/mcp_models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../common/glass_surface.dart';
import 'mcp_common_widgets.dart';
import 'mcp_editors.dart';

/// 网关设置抽屉：收口本机端口/开关、加密密钥库、接入令牌与多设备同步总览，
/// 让主界面的服务列表保持安静整洁。
Future<void> showMcpSettingsDrawer(
  BuildContext context, {
  required String? selectedMachineId,
  required ValueChanged<String> onSelectMachine,
}) {
  return showQingyaAdaptiveSheet<void>(
    context: context,
    desktopMaxWidth: 680,
    mobileHeightFactor: 0.90,
    expandMobileHeight: true,
    builder: (ctx) => _McpSettingsDrawerBody(
      selectedMachineId: selectedMachineId,
      onSelectMachine: onSelectMachine,
    ),
  );
}

class _McpSettingsDrawerBody extends ConsumerStatefulWidget {
  const _McpSettingsDrawerBody({
    required this.selectedMachineId,
    required this.onSelectMachine,
  });

  final String? selectedMachineId;
  final ValueChanged<String> onSelectMachine;

  @override
  ConsumerState<_McpSettingsDrawerBody> createState() =>
      _McpSettingsDrawerBodyState();
}

class _McpSettingsDrawerBodyState
    extends ConsumerState<_McpSettingsDrawerBody> {
  int _section = 0; // 0 常规与端口, 1 密钥, 2 令牌, 3 全部设备

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final desktopEdit = isMcpDesktopEditMode(context);
    final mcpState = ref.watch(mcpGatewayRepositoryProvider);
    final machines = mcpState.machines;
    final activeId = (widget.selectedMachineId != null &&
            machines.any((m) => m.machineId == widget.selectedMachineId))
        ? widget.selectedMachineId
        : (machines.isNotEmpty ? machines.first.machineId : null);
    final activeMachine = activeId == null
        ? null
        : machines.firstWhere((m) => m.machineId == activeId);
    final detail = activeId == null ? null : mcpState.detailFor(activeId);

    return Material(
      type: MaterialType.transparency,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '网关设置',
                        style: TextStyle(
                          fontSize: 16.5,
                          fontWeight: FontWeight.w700,
                          color: c.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '管理端口与全局策略、加密密钥、接入令牌以及所有设备状态',
                        style: TextStyle(fontSize: 12, color: c.textTertiary),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '关闭',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded, size: 19),
                ),
              ],
            ),
            const SizedBox(height: 12),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: SegmentedToggle<int>(
                compact: true,
                value: _section,
                options: [
                  const (0, '常规'),
                  (1, '密钥 (${mcpState.config?.secrets.length ?? 0})'),
                  (2, '令牌 (${mcpState.config?.entryTokens.length ?? 0})'),
                  (3, '设备 (${machines.length})'),
                ],
                onChanged: (idx) => setState(() => _section = idx),
              ),
            ),
            const SizedBox(height: 14),
            Expanded(
              child: switch (_section) {
                1 => _buildSecrets(context, c, desktopEdit, mcpState),
                2 => _buildTokens(context, c, desktopEdit, mcpState),
                3 => _buildMachines(context, c, mcpState, activeId),
                _ => _buildGeneral(
                    context,
                    c,
                    desktopEdit,
                    mcpState,
                    activeMachine,
                    detail,
                  ),
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildGeneral(
    BuildContext context,
    QingyaPalette c,
    bool desktopEdit,
    McpGatewayState mcpState,
    MCPMachineOverviewItem? machine,
    MCPMachineDetailResponse? detail,
  ) {
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final s = mcpState.settings;
    MCPDeviceOverride? configOverride;
    if (machine != null) {
      for (final ov in mcpState.config?.deviceOverrides ?? const <MCPDeviceOverride>[]) {
        if (ov.machineId == machine.machineId) {
          configOverride = ov;
          break;
        }
      }
    }
    final override = detail?.override ??
        configOverride ??
        (machine != null ? MCPDeviceOverride(machineId: machine.machineId) : null);
    final machineEnabled = override?.enabled ?? machine?.summary.enabled ?? true;
    final port = override?.listenPort ??
        (machine?.summary.listenAddr.contains(':') == true
            ? int.tryParse(machine!.summary.listenAddr.split(':').last)
            : null) ??
        s.defaultListenPort;

    return ListView(
      children: [
        if (machine != null) ...[
          _sectionTitle(c, '当前设备 · ${machine.machineName}'),
          _settingRow(
            c,
            title: '开启本机网关',
            subtitle: machine.summary.listenAddr.isNotEmpty
                ? '本机监听 ${machine.summary.listenAddr}'
                : '默认端口 $port',
            trailing: Switch.adaptive(
              value: machineEnabled,
              onChanged: mcpState.busyHint != null
                  ? null
                  : (v) => unawaited(
                        repo.toggleMachineGateway(machine.machineId, v),
                      ),
            ),
          ),
          if (desktopEdit && override != null) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                onPressed: () async {
                  final edited = await showMcpDeviceOverrideEditorSheet(
                    context,
                    machineName: machine.machineName,
                    initial: override,
                    projects: mcpState.config?.projects ?? const [],
                  );
                  if (edited != null) {
                    await repo.upsertDeviceOverride(edited);
                  }
                },
                icon: const Icon(Icons.tune_rounded, size: 15),
                label: const Text('修改端口、键名或项目目录', style: TextStyle(fontSize: 12)),
              ),
            ),
          ],
          const SizedBox(height: 18),
        ],
        _sectionTitle(c, '全局默认策略'),
        _settingRow(
          c,
          title: '默认配置键名',
          subtitle: '写入各客户端配置时使用的服务名称',
          trailing: Text(
            s.defaultServerKey,
            style: qingyaMonoStyle(size: 13, color: c.textPrimary),
          ),
        ),
        _settingRow(
          c,
          title: '默认回环端口',
          subtitle: '单机未自定义端口时统一使用',
          trailing: Text(
            '${s.defaultListenPort}',
            style: qingyaMonoStyle(size: 13, color: c.textPrimary),
          ),
        ),
        _settingRow(
          c,
          title: '保护对话缓存',
          subtitle: s.freezeSessionTools
              ? '已开启：改配置时不打断正在进行的对话，新对话自动生效'
              : '已关闭：改配置后立即通知活跃对话刷新工具',
          trailing: Text(
            s.freezeSessionTools ? '开启' : '关闭',
            style: TextStyle(
              fontSize: 12.5,
              color: s.freezeSessionTools ? c.done : c.textTertiary,
            ),
          ),
        ),
        _settingRow(
          c,
          title: '工具名称长度上限',
          subtitle: '超长名称自动截断并保持唯一性',
          trailing: Text(
            '${s.toolNameBudget} 字符',
            style: qingyaMonoStyle(size: 12.5, color: c.textPrimary),
          ),
        ),
        const SizedBox(height: 10),
        if (desktopEdit)
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.tonalIcon(
              onPressed: () async {
                final edited = await showMcpSettingsEditorSheet(
                  context,
                  initial: s,
                );
                if (edited != null) {
                  await repo.updateSettings(edited);
                }
              },
              icon: const Icon(Icons.edit_outlined, size: 15),
              label: const Text('修改全局策略', style: TextStyle(fontSize: 12)),
            ),
          )
        else
          const McpDesktopOnlyHintCard(
            compact: true,
            subtitle: '修改全局端口、键名与高级策略请在桌面端操作。',
          ),
      ],
    );
  }

  Widget _buildSecrets(
    BuildContext context,
    QingyaPalette c,
    bool desktopEdit,
    McpGatewayState mcpState,
  ) {
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final secrets = mcpState.config?.secrets ?? const <MCPSecretMeta>[];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '服务配置里可用 \${secret:名称} 引用，服务端加密存储、不回显明文',
                style: TextStyle(fontSize: 12, color: c.textTertiary),
              ),
            ),
            if (desktopEdit)
              FilledButton.tonalIcon(
                onPressed: () async {
                  final res = await showMcpSecretEditorSheet(
                    context,
                    machines: mcpState.machines,
                  );
                  if (res != null) {
                    await repo.upsertSecret(res.name, res.req);
                  }
                },
                icon: const Icon(Icons.add_rounded, size: 16),
                label: const Text('新增密钥', style: TextStyle(fontSize: 12)),
              ),
          ],
        ),
        const SizedBox(height: 12),
        if (secrets.isEmpty)
          Expanded(
            child: Center(
              child: Text(
                '暂无保存的密钥，导入含凭据的服务时会自动抽离到这里。',
                style: TextStyle(fontSize: 13, color: c.textTertiary),
              ),
            ),
          )
        else
          Expanded(
            child: ListView.separated(
              itemCount: secrets.length,
              separatorBuilder: (_, __) => Divider(height: 1, color: c.divider),
              itemBuilder: (ctx, i) {
                final sec = secrets[i];
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              sec.name,
                              style: qingyaMonoStyle(
                                size: 13,
                                weight: FontWeight.w600,
                                color: c.textPrimary,
                                tabular: false,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              [
                                sec.scope == kMCPScopeGlobal ? '全局' : sec.scope,
                                sec.maskedHint.isEmpty ? '已加密' : sec.maskedHint,
                                if (sec.description.isNotEmpty) sec.description,
                              ].join(' · '),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: c.textTertiary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (desktopEdit) ...[
                        IconButton(
                          tooltip: '更新密钥值',
                          onPressed: () async {
                            final res = await showMcpSecretEditorSheet(
                              context,
                              existing: sec,
                              machines: mcpState.machines,
                            );
                            if (res != null) {
                              await repo.upsertSecret(res.name, res.req);
                            }
                          },
                          icon: const Icon(Icons.edit_outlined, size: 17),
                        ),
                        IconButton(
                          tooltip: '删除',
                          onPressed: () => unawaited(
                            repo.deleteSecret(sec.name, scope: sec.scope),
                          ),
                          icon: Icon(
                            Icons.delete_outline_rounded,
                            size: 17,
                            color: c.confirm,
                          ),
                        ),
                      ],
                    ],
                  ),
                );
              },
            ),
          ),
      ],
    );
  }

  Widget _buildTokens(
    BuildContext context,
    QingyaPalette c,
    bool desktopEdit,
    McpGatewayState mcpState,
  ) {
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final tokens = mcpState.config?.entryTokens ?? const <MCPEntryToken>[];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '供本机客户端连接网关时验证身份，首次启用已自动生成默认令牌',
                style: TextStyle(fontSize: 12, color: c.textTertiary),
              ),
            ),
            if (desktopEdit)
              FilledButton.tonalIcon(
                onPressed: () async {
                  final req = await showMcpTokenEditorSheet(
                    context,
                    machines: mcpState.machines,
                  );
                  if (req == null) return;
                  final created = await repo.createEntryToken(req);
                  if (created != null && context.mounted) {
                    await showMcpTokenOnceDialog(context, token: created);
                  }
                },
                icon: const Icon(Icons.add_rounded, size: 16),
                label: const Text('新建令牌', style: TextStyle(fontSize: 12)),
              ),
          ],
        ),
        const SizedBox(height: 12),
        if (tokens.isEmpty)
          Expanded(
            child: Center(
              child: Text(
                '暂无接入令牌',
                style: TextStyle(fontSize: 13, color: c.textTertiary),
              ),
            ),
          )
        else
          Expanded(
            child: ListView.separated(
              itemCount: tokens.length,
              separatorBuilder: (_, __) => Divider(height: 1, color: c.divider),
              itemBuilder: (ctx, i) {
                final tk = tokens[i];
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              tk.name,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                                color: c.textPrimary,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              [
                                '···${tk.tokenSuffix}',
                                if (tk.clientKind.isNotEmpty)
                                  mcpClientDisplayName(tk.clientKind),
                                tk.machineId.isEmpty ? '全局' : tk.machineId,
                              ].join(' · '),
                              style: TextStyle(
                                fontSize: 12,
                                color: c.textTertiary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (desktopEdit) ...[
                        IconButton(
                          tooltip: '查看并复制',
                          onPressed: () async {
                            final revealed = await repo.revealEntryToken(tk.id);
                            if (revealed != null && context.mounted) {
                              await showMcpTokenOnceDialog(
                                context,
                                token: revealed,
                                title: '接入令牌 · ${tk.name}',
                              );
                            }
                          },
                          icon: const Icon(Icons.visibility_outlined, size: 17),
                        ),
                        IconButton(
                          tooltip: '重新生成',
                          onPressed: () async {
                            final rotated = await repo.rotateEntryToken(tk.id);
                            if (rotated != null && context.mounted) {
                              await showMcpTokenOnceDialog(
                                context,
                                token: rotated,
                                title: '已重新生成 · ${tk.name}',
                              );
                            }
                          },
                          icon: const Icon(Icons.refresh_rounded, size: 17),
                        ),
                        IconButton(
                          tooltip: '删除',
                          onPressed: () =>
                              unawaited(repo.deleteEntryToken(tk.id)),
                          icon: Icon(
                            Icons.delete_outline_rounded,
                            size: 17,
                            color: c.confirm,
                          ),
                        ),
                      ],
                    ],
                  ),
                );
              },
            ),
          ),
      ],
    );
  }

  Widget _buildMachines(
    BuildContext context,
    QingyaPalette c,
    McpGatewayState mcpState,
    String? activeId,
  ) {
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final machines = mcpState.machines;
    if (machines.isEmpty) {
      return Center(
        child: Text(
          '暂未接入设备',
          style: TextStyle(fontSize: 13, color: c.textTertiary),
        ),
      );
    }

    return ListView.separated(
      itemCount: machines.length,
      separatorBuilder: (_, __) => Divider(height: 1, color: c.divider),
      itemBuilder: (ctx, i) {
        final m = machines[i];
        final isSelected = m.machineId == activeId;
        final dotColor = !m.online
            ? c.offline
            : (m.summary.isRunning
                ? c.done
                : (m.summary.hasPortConflict ? c.confirm : c.working));
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Row(
            children: [
              McpStatusDot(color: dotColor),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      m.machineName,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      m.online
                          ? '${mcpGatewayStateLabel(m.summary.state)} · ${m.summary.upstreamCount} 个服务 · 配置 v${m.summary.configVersion}'
                          : '离线',
                      style: TextStyle(fontSize: 12, color: c.textTertiary),
                    ),
                  ],
                ),
              ),
              if (m.online)
                TextButton(
                  onPressed: () =>
                      unawaited(repo.syncMachineConfig(m.machineId)),
                  child: const Text('同步', style: TextStyle(fontSize: 12)),
                ),
              if (!isSelected)
                FilledButton.tonal(
                  onPressed: () {
                    widget.onSelectMachine(m.machineId);
                    Navigator.of(context).pop();
                  },
                  style: FilledButton.styleFrom(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    minimumSize: const Size(0, 30),
                  ),
                  child: const Text('切换查看', style: TextStyle(fontSize: 12)),
                )
              else
                Text(
                  '当前',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.primary,
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _sectionTitle(QingyaPalette c, String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
          color: c.textSecondary,
        ),
      ),
    );
  }

  Widget _settingRow(
    QingyaPalette c, {
    required String title,
    required String subtitle,
    required Widget trailing,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: TextStyle(fontSize: 12, color: c.textTertiary),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          trailing,
        ],
      ),
    );
  }
}
