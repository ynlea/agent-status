import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../data/prefs/active_connection.dart';
import '../../../data/repo/mcp_repository.dart';
import '../../../data/repo/status_repository.dart';
import '../../../domain/mcp_models.dart';
import '../../../domain/mcp_service_catalog.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import '../common/dashboard_card.dart';
import '../common/glass_surface.dart';
import '../prototype_widgets.dart';
import 'mcp_common_widgets.dart';
import 'mcp_editors.dart';

/// 统一跳转到设置页的「MCP 网关」二级分组：
/// - 桌面宽屏切入 `/settings?section=gateway`
/// - 手机窄屏推入 `/mobile-settings?section=gateway`
void navigateToMcpGatewaySettings(BuildContext context) {
  final wide = isWideLayout(context);
  if (wide) {
    context.go('/settings?section=gateway');
  } else {
    context.push('/mobile-settings?section=gateway');
  }
}

/// 为设置主页「MCP 网关」入口生成实时摘要副标题。
String buildMcpGatewaySettingsSummary(McpGatewayState mcpState) {
  if (!mcpState.initialized && mcpState.config == null && mcpState.machines.isEmpty) {
    return '端口策略、加密密钥、接入令牌与设备同步';
  }
  final s = mcpState.settings;
  final machines = mcpState.machines;
  final onlineCount = machines.where((m) => m.online).length;
  final secretCount = mcpState.config?.secrets.length ?? 0;
  final tokenCount = mcpState.config?.entryTokens.length ?? 0;
  final parts = <String>[
    '默认端口 ${s.defaultListenPort}',
    if (machines.isNotEmpty) '$onlineCount/${machines.length} 在线',
    if (secretCount > 0) '$secretCount 密钥',
    if (tokenCount > 0) '$tokenCount 令牌',
  ];
  return parts.join(' · ');
}

/// 纳入全站设置页二级子页的「MCP 网关」设置视图：
/// 与「连接与服务 / 通知提醒 / 外观与显示 / 关于与更新」完全共用 QingyaGroupCard 与分组排版体系。
class McpGatewaySettingsSection extends ConsumerStatefulWidget {
  const McpGatewaySettingsSection({super.key});

  @override
  ConsumerState<McpGatewaySettingsSection> createState() =>
      _McpGatewaySettingsSectionState();
}

class _McpGatewaySettingsSectionState
    extends ConsumerState<McpGatewaySettingsSection> {
  String? _loadedDetailId;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(
        ref.read(mcpGatewayRepositoryProvider.notifier).ensureInitialized(),
      );
    });
  }

  void _selectMachine(String machineId) {
    ref.read(mcpSelectedMachineIdProvider.notifier).state = machineId;
    _loadedDetailId = machineId;
    unawaited(
      ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .loadMachineDetail(machineId, silent: true),
    );
  }

  Future<void> _showMachinePicker(
    BuildContext context,
    List<MCPMachineOverviewItem> machines,
    String activeId,
  ) async {
    final picked = await showQingyaAdaptiveSheet<String>(
      context: context,
      desktopMaxWidth: 420,
      builder: (ctx) {
        final c = ctx.qingya;
        return Material(
          type: MaterialType.transparency,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '选择配置设备',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '切换后可单独启停该设备的本地网关，或覆写端口、键名与项目目录。',
                  style: TextStyle(fontSize: 12, color: c.textTertiary),
                ),
                const SizedBox(height: 12),
                for (var i = 0; i < machines.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: c.divider),
                  InkWell(
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    onTap: () => Navigator.of(ctx).pop(machines[i].machineId),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 11,
                      ),
                      child: Row(
                        children: [
                          McpStatusDot(
                            color: _machineDotColor(c, machines[i]),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  machines[i].machineName,
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                    color: c.textPrimary,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  machines[i].online
                                      ? '${mcpGatewayStateLabel(machines[i].summary.state)} · ${machines[i].summary.upstreamCount} 个服务 · v${machines[i].summary.configVersion}'
                                      : '离线',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: c.textTertiary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (machines[i].machineId == activeId)
                            Icon(
                              Icons.check_rounded,
                              size: 17,
                              color: c.primary,
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
    if (picked != null && picked.isNotEmpty && mounted) {
      _selectMachine(picked);
    }
  }

  Color _machineDotColor(QingyaPalette c, MCPMachineOverviewItem m) {
    if (!m.online) return c.offline;
    if (m.summary.isRunning) return c.done;
    if (m.summary.hasPortConflict) return c.confirm;
    return c.working;
  }

  Future<void> _openGlobalPolicyEditor(
    BuildContext context,
    McpGatewayRepository repo,
    MCPGatewaySettings initial,
  ) async {
    final edited = await showMcpSettingsEditorSheet(
      context,
      initial: initial,
    );
    if (edited != null) {
      await repo.updateSettings(edited);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final wide = isWideLayout(context);
    final desktopEdit = isMcpDesktopEditMode(context);
    final conn = ref.watch(activeConnectionProvider);
    final isLocalMode = conn.isLocalMode;
    final mcpState = ref.watch(mcpGatewayRepositoryProvider);
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    ref.watch(
      statusRepositoryProvider.select((s) => s.machinesWorkspaceSignature),
    );
    final allowedMachineIds =
        ref.read(statusRepositoryProvider).authoritativeMachineIds;
    final selectedId = ref.watch(mcpSelectedMachineIdProvider);
    final machines = collectKnownMcpMachines(
      mcpState,
      allowedMachineIds: allowedMachineIds,
    );

    final localId = conn.localMachineId.trim();
    final MCPMachineOverviewItem? activeMachine = machines.isEmpty
        ? null
        : isLocalMode
            ? (localId.isNotEmpty
                ? machines.firstWhere(
                    (m) => m.machineId == localId,
                    orElse: () =>
                        machines.where((m) => m.online).firstOrNull ??
                        machines.first,
                  )
                : (machines.where((m) => m.online).firstOrNull ??
                    machines.first))
            : machines.firstWhere(
                (m) => m.machineId == selectedId,
                orElse: () => machines.first,
              );
    final activeDetail = activeMachine == null
        ? null
        : mcpState.detailFor(activeMachine.machineId);

    if (activeMachine != null &&
        _loadedDetailId != activeMachine.machineId &&
        activeDetail == null) {
      _loadedDetailId = activeMachine.machineId;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(
          ref
              .read(mcpGatewayRepositoryProvider.notifier)
              .loadMachineDetail(activeMachine.machineId, silent: true),
        );
      });
    }

    final s = mcpState.settings;
    final busy = mcpState.busyHint != null;
    final secrets = mcpState.config?.secrets ?? const <MCPSecretMeta>[];
    final tokens = mcpState.config?.entryTokens ?? const <MCPEntryToken>[];

    MCPDeviceOverride? configOverride;
    if (activeMachine != null) {
      for (final ov in mcpState.config?.deviceOverrides ?? const <MCPDeviceOverride>[]) {
        if (ov.machineId == activeMachine.machineId) {
          configOverride = ov;
          break;
        }
      }
    }
    final override = activeDetail?.override ??
        configOverride ??
        (activeMachine != null
            ? MCPDeviceOverride(machineId: activeMachine.machineId)
            : null);
    final machineEnabled =
        override?.enabled ?? activeMachine?.summary.enabled ?? true;
    final effectivePort = override?.listenPort ??
        (activeMachine?.summary.listenAddr.contains(':') == true
            ? int.tryParse(activeMachine!.summary.listenAddr.split(':').last)
            : null) ??
        s.defaultListenPort;
    final effectiveKey = (override?.serverKey.isNotEmpty == true)
        ? override!.serverKey
        : s.defaultServerKey;
    final overrideSummaryParts = <String>[
      '${override?.listenHost.isNotEmpty == true ? override!.listenHost : kMCPDefaultListenHost}:$effectivePort',
      effectiveKey,
      if ((override?.projectRoots.length ?? 0) > 0)
        '${override!.projectRoots.length} 个目录',
    ];
    final proxySummary = _proxySummaryLabel(override?.proxy);
    final hasCustomProxy =
        override?.proxy?.normalizedMode == kMCPProxyModeCustom &&
            (override?.proxy?.url.trim().isNotEmpty ?? false);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (mcpState.error != null && mcpState.error!.trim().isNotEmpty) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            margin: const EdgeInsets.only(bottom: 14),
            decoration: BoxDecoration(
              color: c.confirmSoft,
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(color: c.confirm.withValues(alpha: 0.22)),
            ),
            child: Row(
              children: [
                Icon(Icons.error_outline_rounded, size: 16, color: c.confirm),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    mcpState.error!,
                    style: TextStyle(fontSize: 12.5, color: c.confirm),
                  ),
                ),
                TextButton(
                  onPressed: () => unawaited(repo.refreshAll()),
                  style: TextButton.styleFrom(
                    foregroundColor: c.confirm,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 30),
                  ),
                  child: const Text('重试'),
                ),
              ],
            ),
          ),
        ],
        if (mcpState.busyHint != null) ...[
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Row(
              children: [
                SizedBox(
                  width: 13,
                  height: 13,
                  child: CircularProgressIndicator(
                    strokeWidth: 1.8,
                    color: c.primary,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    mcpState.busyHint!,
                    style: TextStyle(fontSize: 12, color: c.textSecondary),
                  ),
                ),
              ],
            ),
          ),
        ],
        if (!wide) ...[
          QingyaGroupCard(
            children: [
              _GatewaySettingRow(
                icon: Icons.hub_outlined,
                label: '打开 MCP 网关控制台',
                value: '实时路由与服务',
                accentValue: true,
                onTap: () => navigateToMcpGateway(context, ref),
              ),
            ],
          ),
          const SizedBox(height: 18),
        ],

        // 1. 设备网关设置
        const QingyaSectionCaption('设备网关'),
        QingyaGroupCard(
          children: [
            if (activeMachine == null)
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
                child: Text(
                  '暂未接入设备，设备上线后可在此控制单机网关开关、端口与同步状态。',
                  style: TextStyle(fontSize: 12.5, color: c.textTertiary),
                ),
              )
            else ...[
              if (!isLocalMode && machines.length > 1) ...[
                _GatewaySettingRow(
                  icon: Icons.devices_outlined,
                  label: '当前设备',
                  value: activeMachine.machineName,
                  leadingDotColor: _machineDotColor(c, activeMachine),
                  onTap: () => unawaited(
                    _showMachinePicker(
                      context,
                      machines,
                      activeMachine.machineId,
                    ),
                  ),
                ),
                Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
              ],
              _GatewaySwitchRow(
                label: '开启本机网关',
                subtitle: activeMachine.summary.listenAddr.isNotEmpty
                    ? '${activeMachine.machineName} · 监听 ${activeMachine.summary.listenAddr}'
                    : '${activeMachine.machineName} · 默认端口 $effectivePort',
                value: machineEnabled,
                onChanged: busy
                    ? null
                    : (v) => unawaited(
                          repo.toggleMachineGateway(activeMachine.machineId, v),
                        ),
              ),
              Divider(height: 1, indent: 16, endIndent: 16, color: c.divider),
              _GatewaySettingRow(
                icon: Icons.tune_outlined,
                label: '单机端口、键名与目录覆写',
                value: overrideSummaryParts.join(' · '),
                monoValue: true,
                onTap: (desktopEdit && override != null && !busy)
                    ? () async {
                        final edited = await showMcpDeviceOverrideEditorSheet(
                          context,
                          machineName: activeMachine.machineName,
                          initial: override,
                          projects: mcpState.config?.projects ?? const [],
                        );
                        if (edited != null) {
                          await repo.upsertDeviceOverride(edited);
                        }
                      }
                    : null,
              ),
              Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
              _GatewaySettingRow(
                icon: Icons.public_rounded,
                label: '网络代理',
                value: proxySummary,
                monoValue: hasCustomProxy,
                onTap: (override != null && !busy)
                    ? () async {
                        final edited = await showMcpDeviceProxySheet(
                          context,
                          machine: activeMachine,
                          initial: override,
                          canEdit: desktopEdit,
                        );
                        if (edited != null) {
                          await repo.upsertDeviceOverride(edited);
                        }
                      }
                    : null,
              ),
              Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
              _GatewaySettingRow(
                icon: Icons.sync_rounded,
                label: '立即同步配置',
                value: activeMachine.online
                    ? '配置 v${activeMachine.summary.configVersion} · 点击同步'
                    : '设备离线',
                accentValue: activeMachine.online,
                onTap: (activeMachine.online && !busy)
                    ? () => unawaited(
                          repo.syncMachineConfig(activeMachine.machineId),
                        )
                    : null,
              ),
            ],
          ],
        ),

        // 2. 全局默认策略
        const SizedBox(height: 20),
        const QingyaSectionCaption('全局默认策略'),
        QingyaGroupCard(
          children: [
            _GatewaySettingRow(
              icon: Icons.label_outline_rounded,
              label: '默认配置键名',
              value: s.defaultServerKey,
              monoValue: true,
              onTap: (desktopEdit && !busy)
                  ? () => unawaited(_openGlobalPolicyEditor(context, repo, s))
                  : null,
            ),
            Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
            _GatewaySettingRow(
              icon: Icons.lan_outlined,
              label: '默认回环端口',
              value: '${s.defaultListenPort}',
              monoValue: true,
              onTap: (desktopEdit && !busy)
                  ? () => unawaited(_openGlobalPolicyEditor(context, repo, s))
                  : null,
            ),
            Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
            _GatewaySettingRow(
              icon: Icons.short_text_rounded,
              label: '工具名称长度上限',
              value: '${s.toolNameBudget} 字符',
              monoValue: true,
              onTap: (desktopEdit && !busy)
                  ? () => unawaited(_openGlobalPolicyEditor(context, repo, s))
                  : null,
            ),
            Divider(height: 1, indent: 16, endIndent: 16, color: c.divider),
            _GatewaySwitchRow(
              label: '保护对话缓存',
              subtitle: s.freezeSessionTools
                  ? '改配置时不打断进行中的对话，新对话自动生效'
                  : '改配置后立即通知活跃对话刷新工具列表',
              value: s.freezeSessionTools,
              onChanged: (desktopEdit && !busy)
                  ? (v) => unawaited(
                        repo.updateSettings(
                          s.copyWith(freezeSessionTools: v),
                          optimistic: true,
                        ),
                      )
                  : null,
            ),
            Divider(height: 1, indent: 16, endIndent: 16, color: c.divider),
            _GatewaySwitchRow(
              label: '新设备默认启用网关',
              subtitle: '新配对设备接入时自动开启本机回环代理',
              value: s.defaultEnabled,
              onChanged: (desktopEdit && !busy)
                  ? (v) => unawaited(
                        repo.updateSettings(
                          s.copyWith(defaultEnabled: v),
                          optimistic: true,
                        ),
                      )
                  : null,
            ),
            Divider(height: 1, indent: 16, endIndent: 16, color: c.divider),
            _GatewaySwitchRow(
              label: '本机留存脱敏调用明细',
              subtitle: '开启后支持按需查看脱敏参数与重新执行',
              value: s.recordCallPayloads,
              onChanged: (desktopEdit && !busy)
                  ? (v) => unawaited(
                        repo.updateSettings(
                          s.copyWith(recordCallPayloads: v),
                          optimistic: true,
                        ),
                      )
                  : null,
            ),
            if (desktopEdit) ...[
              Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
              _GatewaySettingRow(
                icon: Icons.timer_outlined,
                label: '修改全部全局策略',
                value:
                    '空闲 ${s.idleStopMinutes}m · 排空 ${s.drainTimeoutSec}s',
                accentValue: true,
                onTap: busy
                    ? null
                    : () => unawaited(_openGlobalPolicyEditor(context, repo, s)),
              ),
            ],
          ],
        ),

        // 3. 加密密钥库
        const SizedBox(height: 20),
        _SectionCaptionRow(
          title: '加密密钥（${secrets.length}）',
          trailing: desktopEdit
              ? TextButton.icon(
                  onPressed: busy
                      ? null
                      : () async {
                          final res = await showMcpSecretEditorSheet(
                            context,
                            machines: mcpState.machines,
                          );
                          if (res != null) {
                            await repo.upsertSecret(res.name, res.req);
                          }
                        },
                  style: TextButton.styleFrom(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  icon: const Icon(Icons.add_rounded, size: 15),
                  label: const Text('新增密钥', style: TextStyle(fontSize: 12.5)),
                )
              : null,
        ),
        QingyaGroupCard(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 11, 16, 10),
              child: Text(
                '服务配置中可使用 \${secret:名称} 引用凭据，服务端加密存储且不回显明文。',
                style: TextStyle(fontSize: 12, color: c.textTertiary),
              ),
            ),
            Divider(height: 1, color: c.divider),
            if (secrets.isEmpty)
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
                child: Text(
                  '暂无保存的密钥，一键导入含凭据的服务时会自动抽离到这里。',
                  style: TextStyle(fontSize: 12.5, color: c.textTertiary),
                ),
              )
            else
              for (var i = 0; i < secrets.length; i++) ...[
                if (i > 0)
                  Divider(
                    height: 1,
                    indent: 46,
                    endIndent: 16,
                    color: c.divider,
                  ),
                _SecretItemRow(
                  secret: secrets[i],
                  desktopEdit: desktopEdit,
                  busy: busy,
                  onEdit: () async {
                    final res = await showMcpSecretEditorSheet(
                      context,
                      existing: secrets[i],
                      machines: mcpState.machines,
                    );
                    if (res != null) {
                      await repo.upsertSecret(res.name, res.req);
                    }
                  },
                  onDelete: () async {
                    final ok = await showMcpConfirmDialog(
                      context,
                      title: '删除加密密钥',
                      message:
                          '确定删除密钥「${secrets[i].name}」吗？引用该密钥的服务将无法读取凭据。',
                    );
                    if (ok) {
                      await repo.deleteSecret(
                        secrets[i].name,
                        scope: secrets[i].scope,
                      );
                    }
                  },
                ),
              ],
          ],
        ),

        // 4. 接入令牌
        const SizedBox(height: 20),
        _SectionCaptionRow(
          title: '接入令牌（${tokens.length}）',
          trailing: desktopEdit
              ? TextButton.icon(
                  onPressed: busy
                      ? null
                      : () async {
                          final req = await showMcpTokenEditorSheet(
                            context,
                            machines: mcpState.machines,
                          );
                          if (req == null) return;
                          final created = await repo.createEntryToken(req);
                          if (created != null && context.mounted) {
                            await showMcpTokenOnceDialog(
                              context,
                              token: created,
                            );
                          }
                        },
                  style: TextButton.styleFrom(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  icon: const Icon(Icons.add_rounded, size: 15),
                  label: const Text('新建令牌', style: TextStyle(fontSize: 12.5)),
                )
              : null,
        ),
        QingyaGroupCard(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 11, 16, 10),
              child: Text(
                '供本机编程助手连接网关时验证身份，首次启用已自动生成默认令牌。',
                style: TextStyle(fontSize: 12, color: c.textTertiary),
              ),
            ),
            Divider(height: 1, color: c.divider),
            if (tokens.isEmpty)
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
                child: Text(
                  '暂无接入令牌',
                  style: TextStyle(fontSize: 12.5, color: c.textTertiary),
                ),
              )
            else
              for (var i = 0; i < tokens.length; i++) ...[
                if (i > 0)
                  Divider(
                    height: 1,
                    indent: 46,
                    endIndent: 16,
                    color: c.divider,
                  ),
                _TokenItemRow(
                  token: tokens[i],
                  desktopEdit: desktopEdit,
                  busy: busy,
                  onReveal: () async {
                    final revealed = await repo.revealEntryToken(tokens[i].id);
                    if (revealed != null && context.mounted) {
                      await showMcpTokenOnceDialog(
                        context,
                        token: revealed,
                        title: '接入令牌 · ${tokens[i].name}',
                      );
                    }
                  },
                  onRotate: () async {
                    final ok = await showMcpConfirmDialog(
                      context,
                      title: '轮换入口令牌',
                      message:
                          '重新生成后，令牌「${tokens[i].name}」的旧值将立即失效，已配置的客户端需同步更新。确认继续吗？',
                      confirmLabel: '确认重新生成',
                      danger: false,
                    );
                    if (!ok) return;
                    final rotated = await repo.rotateEntryToken(tokens[i].id);
                    if (rotated != null && context.mounted) {
                      await showMcpTokenOnceDialog(
                        context,
                        token: rotated,
                        title: '已重新生成 · ${tokens[i].name}',
                      );
                    }
                  },
                  onDelete: () async {
                    final ok = await showMcpConfirmDialog(
                      context,
                      title: '删除入口令牌',
                      message:
                          '确定删除令牌「${tokens[i].name}」吗？正在使用该令牌的客户端将断开鉴权。',
                    );
                    if (ok) {
                      await repo.deleteEntryToken(tokens[i].id);
                    }
                  },
                ),
              ],
          ],
        ),

        // 5. 全部设备同步状态（仅联机多设备模式展示，默认折叠保持页面简洁）
        if (!isLocalMode && machines.isNotEmpty) ...[
          const SizedBox(height: 16),
          QingyaCollapsibleSection(
            title: '全部设备同步状态（${machines.length} 台）',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < machines.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: c.divider),
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 9),
                    child: Row(
                      children: [
                        McpStatusDot(color: _machineDotColor(c, machines[i])),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                machines[i].machineName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: c.textPrimary,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                machines[i].online
                                    ? '${mcpGatewayStateLabel(machines[i].summary.state)} · ${machines[i].summary.upstreamCount} 个服务 · v${machines[i].summary.configVersion}'
                                    : '离线',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: c.textTertiary,
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (machines[i].online)
                          TextButton(
                            onPressed: busy
                                ? null
                                : () => unawaited(
                                      repo.syncMachineConfig(
                                        machines[i].machineId,
                                      ),
                                    ),
                            style: TextButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 8),
                              minimumSize: const Size(0, 30),
                            ),
                            child: const Text(
                              '同步',
                              style: TextStyle(fontSize: 12),
                            ),
                          ),
                        if (machines[i].machineId != activeMachine?.machineId)
                          TextButton(
                            onPressed: () =>
                                _selectMachine(machines[i].machineId),
                            style: TextButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 8),
                              minimumSize: const Size(0, 30),
                            ),
                            child: const Text(
                              '设为当前',
                              style: TextStyle(fontSize: 12),
                            ),
                          )
                        else
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            child: Text(
                              '当前',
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
              ],
            ),
          ),
        ],

        if (!desktopEdit) ...[
          const SizedBox(height: 14),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              '手机端支持启停本机网关与触发同步；端口覆写、全局策略、加密密钥与接入令牌请在桌面端编辑。',
              style: TextStyle(
                fontSize: 12,
                color: c.textTertiary,
                height: 1.45,
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _SectionCaptionRow extends StatelessWidget {
  const _SectionCaptionRow({
    required this.title,
    this.trailing,
  });

  final String title;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Padding(
      padding: const EdgeInsets.only(left: 6, right: 2, bottom: 8),
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              style: TextStyle(
                fontSize: 12,
                color: c.textTertiary,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.2,
              ),
            ),
          ),
          if (trailing != null) trailing!,
        ],
      ),
    );
  }
}

class _GatewaySettingRow extends StatelessWidget {
  const _GatewaySettingRow({
    required this.icon,
    required this.label,
    required this.value,
    this.onTap,
    this.accentValue = false,
    this.monoValue = false,
    this.leadingDotColor,
  });

  final IconData icon;
  final String label;
  final String value;
  final VoidCallback? onTap;
  final bool accentValue;
  final bool monoValue;
  final Color? leadingDotColor;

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
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    if (leadingDotColor != null) ...[
                      McpStatusDot(color: leadingDotColor!, size: 7),
                      const SizedBox(width: 6),
                    ],
                    Flexible(
                      child: Text(
                        value,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.right,
                        style: monoValue
                            ? qingyaMonoStyle(
                                size: 12.5,
                                weight: accentValue
                                    ? FontWeight.w600
                                    : FontWeight.w500,
                                color: accentValue
                                    ? c.primary
                                    : c.textSecondary,
                                tabular: false,
                              )
                            : TextStyle(
                                fontSize: 12.5,
                                fontWeight: accentValue
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                                color: accentValue
                                    ? c.primary
                                    : c.textSecondary,
                                fontFeatures: kTabularFigures,
                              ),
                      ),
                    ),
                  ],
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

class _GatewaySwitchRow extends StatelessWidget {
  const _GatewaySwitchRow({
    required this.label,
    required this.value,
    required this.onChanged,
    this.subtitle,
  });

  final String label;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 52),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
        child: Row(
          children: [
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

class _SecretItemRow extends StatelessWidget {
  const _SecretItemRow({
    required this.secret,
    required this.desktopEdit,
    required this.busy,
    required this.onEdit,
    required this.onDelete,
  });

  final MCPSecretMeta secret;
  final bool desktopEdit;
  final bool busy;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
      child: Row(
        children: [
          Icon(Icons.vpn_key_outlined, size: 17, color: c.textSecondary),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  secret.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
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
                    secret.scope == kMCPScopeGlobal ? '全局' : secret.scope,
                    secret.maskedHint.isEmpty ? '已加密' : secret.maskedHint,
                    if (secret.description.isNotEmpty) secret.description,
                  ].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: c.textTertiary),
                ),
              ],
            ),
          ),
          if (desktopEdit) ...[
            IconButton(
              tooltip: '更新密钥值',
              visualDensity: VisualDensity.compact,
              onPressed: busy ? null : onEdit,
              icon: const Icon(Icons.edit_outlined, size: 17),
            ),
            IconButton(
              tooltip: '删除',
              visualDensity: VisualDensity.compact,
              onPressed: busy ? null : onDelete,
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
  }
}

class _TokenItemRow extends StatelessWidget {
  const _TokenItemRow({
    required this.token,
    required this.desktopEdit,
    required this.busy,
    required this.onReveal,
    required this.onRotate,
    required this.onDelete,
  });

  final MCPEntryToken token;
  final bool desktopEdit;
  final bool busy;
  final VoidCallback onReveal;
  final VoidCallback onRotate;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final suffix = token.tokenSuffix.startsWith('···')
        ? token.tokenSuffix
        : '···${token.tokenSuffix}';
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
      child: Row(
        children: [
          Icon(Icons.badge_outlined, size: 17, color: c.textSecondary),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  token.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  [
                    suffix,
                    if (token.clientKind.isNotEmpty)
                      mcpClientDisplayName(token.clientKind),
                    token.machineId.isEmpty ? '全局' : token.machineId,
                  ].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: c.textTertiary),
                ),
              ],
            ),
          ),
          if (desktopEdit) ...[
            IconButton(
              tooltip: '查看并复制',
              visualDensity: VisualDensity.compact,
              onPressed: busy ? null : onReveal,
              icon: const Icon(Icons.visibility_outlined, size: 17),
            ),
            IconButton(
              tooltip: '重新生成',
              visualDensity: VisualDensity.compact,
              onPressed: busy ? null : onRotate,
              icon: const Icon(Icons.refresh_rounded, size: 17),
            ),
            IconButton(
              tooltip: '删除',
              visualDensity: VisualDensity.compact,
              onPressed: busy ? null : onDelete,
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
  }
}

String _proxySummaryLabel(MCPProxyConfig? proxy) {
  final mode = proxy?.normalizedMode ?? kMCPProxyModeSystem;
  switch (mode) {
    case kMCPProxyModeDirect:
      return '强制直连';
    case kMCPProxyModeCustom:
      final url = redactMcpProxyUrl(proxy?.url ?? '');
      return url.isNotEmpty ? url : '自定义代理';
    default:
      return '跟随系统代理';
  }
}

/// 单台设备的网络代理配置与连通性测试弹层（支持系统代理快捷检测填入 + 即时可用性测试）。
Future<MCPDeviceOverride?> showMcpDeviceProxySheet(
  BuildContext context, {
  required MCPMachineOverviewItem machine,
  required MCPDeviceOverride initial,
  bool canEdit = true,
}) {
  return showQingyaAdaptiveSheet<MCPDeviceOverride>(
    context: context,
    desktopMaxWidth: 540,
    mobileHeightFactor: 0.86,
    builder: (ctx) => _McpDeviceProxySheet(
      machine: machine,
      initial: initial,
      canEdit: canEdit,
    ),
  );
}

class _McpDeviceProxySheet extends ConsumerStatefulWidget {
  const _McpDeviceProxySheet({
    required this.machine,
    required this.initial,
    required this.canEdit,
  });

  final MCPMachineOverviewItem machine;
  final MCPDeviceOverride initial;
  final bool canEdit;

  @override
  ConsumerState<_McpDeviceProxySheet> createState() =>
      _McpDeviceProxySheetState();
}

class _McpDeviceProxySheetState extends ConsumerState<_McpDeviceProxySheet> {
  late String _mode =
      widget.initial.proxy?.normalizedMode ?? kMCPProxyModeSystem;
  late final TextEditingController _urlCtrl = TextEditingController(
    text: widget.initial.proxy?.url ?? '',
  );
  late final TextEditingController _noProxyCtrl = TextEditingController(
    text: widget.initial.proxy?.noProxy ?? '',
  );
  final TextEditingController _testUrlCtrl = TextEditingController(
    text: kMCPDefaultProxyTestUrl,
  );

  bool _detecting = false;
  MCPDetectedProxyInfo? _detected;
  bool _testing = false;
  MCPProxyTestResult? _testResult;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (widget.machine.online) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_detectSystemProxy());
      });
    }
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    _noProxyCtrl.dispose();
    _testUrlCtrl.dispose();
    super.dispose();
  }

  Future<void> _detectSystemProxy() async {
    if (!widget.machine.online || _detecting) return;
    setState(() => _detecting = true);
    try {
      final info = await ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .detectMachineProxy(widget.machine.machineId);
      if (mounted) {
        setState(() => _detected = info);
      }
    } finally {
      if (mounted) setState(() => _detecting = false);
    }
  }

  ({MCPProxyConfig? config, String? error}) _buildDraftProxy() {
    if (_mode == kMCPProxyModeDirect) {
      return (config: const MCPProxyConfig(mode: kMCPProxyModeDirect), error: null);
    }
    if (_mode == kMCPProxyModeSystem) {
      final noProxy = _noProxyCtrl.text.trim();
      return (
        config: noProxy.isEmpty
            ? null
            : MCPProxyConfig(mode: kMCPProxyModeSystem, noProxy: noProxy),
        error: null,
      );
    }
    var rawUrl = _urlCtrl.text.trim();
    if (rawUrl.isEmpty) {
      return (config: null, error: '请填写自定义代理地址，例如 http://127.0.0.1:7890');
    }
    if (!rawUrl.contains('://')) {
      rawUrl = 'http://$rawUrl';
    }
    final parsed = Uri.tryParse(rawUrl);
    final scheme = parsed?.scheme.toLowerCase() ?? '';
    if (parsed == null ||
        parsed.host.isEmpty ||
        (scheme != 'http' &&
            scheme != 'https' &&
            scheme != 'socks5' &&
            scheme != 'socks5h')) {
      return (
        config: null,
        error: '代理地址格式无效，仅支持 http://、https://、socks5:// 或 socks5h://',
      );
    }
    return (
      config: MCPProxyConfig(
        mode: kMCPProxyModeCustom,
        url: rawUrl,
        noProxy: _noProxyCtrl.text.trim(),
      ),
      error: null,
    );
  }

  void _quickFillDetected() {
    final det = _detected;
    if (det == null || !det.detected || det.url.trim().isEmpty) return;
    setState(() {
      _mode = kMCPProxyModeCustom;
      _urlCtrl.text = det.url.trim();
      if (det.noProxy.trim().isNotEmpty && _noProxyCtrl.text.trim().isEmpty) {
        _noProxyCtrl.text = det.noProxy.trim();
      }
      _error = null;
      _testResult = null;
    });
  }

  Future<void> _runTest() async {
    if (!widget.machine.online || _testing) return;
    final draft = _buildDraftProxy();
    if (draft.error != null) {
      setState(() => _error = draft.error);
      return;
    }
    setState(() {
      _error = null;
      _testing = true;
      _testResult = null;
    });
    try {
      final res = await ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .testMachineProxy(
            widget.machine.machineId,
            proxy: draft.config ?? const MCPProxyConfig(mode: kMCPProxyModeSystem),
            testUrl: _testUrlCtrl.text.trim(),
          );
      if (mounted) {
        setState(() {
          _testResult = res;
          if (res.systemProxy.detected || _detected == null) {
            _detected = res.systemProxy;
          }
        });
      }
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  void _submit() {
    final draft = _buildDraftProxy();
    if (draft.error != null) {
      setState(() => _error = draft.error);
      return;
    }
    Navigator.of(context).pop(
      widget.initial.copyWith(
        proxy: draft.config,
        clearProxy: draft.config == null,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final inputFill = c.isDark
        ? c.surfaceSubtle.withValues(alpha: 0.72)
        : c.surfaceSubtle.withValues(alpha: 0.85);
    final det = _detected;

    InputDecoration cleanDecoration({
      required String hintText,
      Widget? suffixIcon,
    }) {
      return InputDecoration(
        hintText: hintText,
        hintStyle: TextStyle(fontSize: 12.5, color: c.textTertiary),
        filled: true,
        fillColor: inputFill,
        isDense: true,
        suffixIcon: suffixIcon,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 11,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          borderSide: BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          borderSide: BorderSide(
            color: c.primary.withValues(alpha: 0.55),
            width: 1.2,
          ),
        ),
      );
    }

    return Material(
      type: MaterialType.transparency,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(22, 18, 22, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '网络代理 · ${widget.machine.machineName}',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: c.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        '作用于该设备网关拉起的本机进程与远程服务连接，单服务可用环境变量单独覆写。',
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
            const SizedBox(height: 16),

            // 三模式切换胶囊
            SegmentedToggle<String>(
              compact: true,
              value: _mode,
              options: const [
                (kMCPProxyModeSystem, '跟随系统'),
                (kMCPProxyModeCustom, '自定义代理'),
                (kMCPProxyModeDirect, '强制直连'),
              ],
              onChanged: widget.canEdit
                  ? (v) => setState(() {
                        _mode = v;
                        _error = null;
                        _testResult = null;
                      })
                  : (_) {},
            ),
            const SizedBox(height: 14),

            // 设备系统代理探测卡片
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
              decoration: BoxDecoration(
                color: inputFill,
                borderRadius: BorderRadius.circular(QingyaRadius.md),
              ),
              child: Row(
                children: [
                  if (_detecting)
                    SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 1.8,
                        color: c.primary,
                      ),
                    )
                  else
                    McpStatusDot(
                      color: !widget.machine.online
                          ? c.offline
                          : (det?.detected == true ? c.done : c.textTertiary),
                      size: 7.5,
                    ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          !widget.machine.online
                              ? '设备当前离线'
                              : _detecting
                                  ? '正在读取设备系统代理…'
                                  : (det?.detected == true
                                      ? '检测到本机代理（${mcpProxySourceLabel(det!.source)}）'
                                      : '未检测到本机系统代理'),
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          !widget.machine.online
                              ? '仍可先保存代理配置，设备重新上线后自动同步。'
                              : (det?.detected == true
                                  ? det!.url
                                  : '选择「跟随系统」时将直连外网；也可切到自定义手动填写。'),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: det?.detected == true
                              ? qingyaMonoStyle(
                                  size: 12,
                                  color: c.textSecondary,
                                  tabular: false,
                                )
                              : TextStyle(fontSize: 11.5, color: c.textTertiary),
                        ),
                      ],
                    ),
                  ),
                  if (widget.machine.online) ...[
                    if (widget.canEdit &&
                        det?.detected == true &&
                        det!.url.trim().isNotEmpty) ...[
                      const SizedBox(width: 8),
                      McpSoftActionButton(
                        label: '一键填入',
                        compact: true,
                        onTap: _quickFillDetected,
                      ),
                    ],
                    IconButton(
                      tooltip: '重新检测',
                      visualDensity: VisualDensity.compact,
                      onPressed: _detecting ? null : () => unawaited(_detectSystemProxy()),
                      icon: Icon(
                        Icons.refresh_rounded,
                        size: 17,
                        color: c.textSecondary,
                      ),
                    ),
                  ],
                ],
              ),
            ),

            if (_mode == kMCPProxyModeCustom) ...[
              const SizedBox(height: 14),
              Text(
                '代理地址',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: c.textSecondary,
                ),
              ),
              const SizedBox(height: 6),
              TextField(
                controller: _urlCtrl,
                enabled: widget.canEdit,
                style: qingyaMonoStyle(
                  size: 12.5,
                  color: c.textPrimary,
                  tabular: false,
                ),
                onChanged: (_) {
                  if (_error != null) setState(() => _error = null);
                },
                decoration: cleanDecoration(
                  hintText: 'http://127.0.0.1:7890 或 socks5://127.0.0.1:7891',
                ),
              ),
              const SizedBox(height: 12),
              Text(
                '直连白名单（可选，逗号分隔）',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: c.textSecondary,
                ),
              ),
              const SizedBox(height: 6),
              TextField(
                controller: _noProxyCtrl,
                enabled: widget.canEdit,
                style: qingyaMonoStyle(
                  size: 12.5,
                  color: c.textPrimary,
                  tabular: false,
                ),
                decoration: cleanDecoration(
                  hintText: '默认已跳过 localhost,127.0.0.1,::1，可追加 *.internal',
                ),
              ),
            ],

            if (_mode == kMCPProxyModeDirect) ...[
              const SizedBox(height: 12),
              Text(
                '强制直连会清空网关子进程继承的系统代理环境变量，远程服务也不走任何代理。',
                style: TextStyle(fontSize: 12, color: c.textTertiary),
              ),
            ],

            // 代理可用性测试区
            if (widget.machine.online) ...[
              const SizedBox(height: 16),
              Text(
                '测试代理可用性',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: c.textSecondary,
                ),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _testUrlCtrl,
                      style: qingyaMonoStyle(
                        size: 12,
                        color: c.textPrimary,
                        tabular: false,
                      ),
                      decoration: cleanDecoration(
                        hintText: kMCPDefaultProxyTestUrl,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  McpSoftActionButton(
                    label: '测试连接',
                    icon: Icons.bolt_rounded,
                    loading: _testing,
                    compact: true,
                    onTap: _testing ? null : () => unawaited(_runTest()),
                  ),
                ],
              ),
              if (_testResult != null) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 9,
                  ),
                  decoration: BoxDecoration(
                    color: _testResult!.ok ? c.doneSoft : c.confirmSoft,
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                  ),
                  child: Text(
                    _testResult!.ok
                        ? '连通正常 · HTTP ${_testResult!.statusCode} · ${_testResult!.latencyMs} ms · ${_testResult!.effectiveProxy.isNotEmpty ? '经由 ${_testResult!.effectiveProxy}' : '直连'}'
                        : '连通失败 · ${_testResult!.error.isNotEmpty ? _testResult!.error : '目标不可达'}',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: _testResult!.ok ? c.done : c.confirm,
                    ),
                  ),
                ),
              ],
            ],

            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(
                _error!,
                style: TextStyle(fontSize: 12, color: c.confirm),
              ),
            ],

            const SizedBox(height: 18),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text(widget.canEdit ? '取消' : '关闭'),
                ),
                if (widget.canEdit) ...[
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _submit,
                    child: const Text('保存代理配置'),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}
