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

/// Tab 2：全局服务模板、逻辑项目、AES-256-GCM 加密密钥库与多命名入口令牌。
class McpServicesTab extends ConsumerWidget {
  const McpServicesTab({
    super.key,
    required this.state,
    required this.selectedMachineId,
  });

  final McpGatewayState state;
  final String? selectedMachineId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final desktopEdit = isMcpDesktopEditMode(context);
    final config = state.config;
    final upstreams = config?.upstreams ?? const <MCPUpstreamTemplate>[];
    final projects = config?.projects ?? const <MCPProject>[];
    final secrets = config?.secrets ?? const <MCPSecretMeta>[];
    final tokens = config?.entryTokens ?? const <MCPEntryToken>[];
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!desktopEdit) ...[
          const McpDesktopOnlyHintCard(
            subtitle: '手机端可直接启停全局服务模板；新建/编辑模板、逻辑项目、密钥值与令牌请在轻芽桌面端操作。',
          ),
          const SizedBox(height: 14),
        ],
        // 1. 全局上游服务模板
        DashboardCard(
          title: '全局上游服务模板（${upstreams.length}）',
          subtitle: '跨设备同步下发，支持 \${secret:NAME} 加密引用与单机字段级覆写',
          trailing: desktopEdit
              ? FilledButton.tonalIcon(
                  onPressed: () async {
                    final created = await showMcpUpstreamEditorSheet(
                      context,
                      sheetTitle: '新建全局 MCP 服务模板',
                    );
                    if (created != null) {
                      await repo.upsertGlobalUpstream(created);
                    }
                  },
                  icon: const Icon(Icons.add_rounded, size: 16),
                  label: const Text('新建服务', style: TextStyle(fontSize: 12)),
                )
              : null,
          child: upstreams.isEmpty
              ? const EmptyState(
                  compact: true,
                  icon: Icons.extension_outlined,
                  title: '尚未添加全局 MCP 服务',
                  subtitle: '可在桌面端手动新建，或在「客户端接入」页直接扫描导入现有配置',
                )
              : Column(
                  children: [
                    for (var i = 0; i < upstreams.length; i++) ...[
                      if (i > 0) Divider(height: 18, color: c.divider),
                      _UpstreamTemplateRow(
                        template: upstreams[i],
                        desktopEdit: desktopEdit,
                        onToggle: (v) => unawaited(
                          repo.toggleGlobalUpstream(upstreams[i], v),
                        ),
                        onEdit: () async {
                          final updated = await showMcpUpstreamEditorSheet(
                            context,
                            initial: upstreams[i],
                            sheetTitle: '编辑全局服务 · ${upstreams[i].displayTitle}',
                          );
                          if (updated != null) {
                            await repo.upsertGlobalUpstream(updated);
                          }
                        },
                        onDelete: () => unawaited(
                          repo.deleteGlobalUpstream(upstreams[i].id),
                        ),
                        onTest: selectedMachineId == null
                            ? null
                            : () => unawaited(
                                  repo
                                      .testUpstream(
                                        selectedMachineId!,
                                        upstreams[i].serviceId,
                                      )
                                      .then((res) {
                                    if (context.mounted && res != null) {
                                      ScaffoldMessenger.of(context)
                                          .showSnackBar(
                                        SnackBar(
                                          content: Text(
                                            res.ok
                                                ? '${upstreams[i].displayTitle} 连通正常（${res.toolCount} 工具 · ~${res.estimatedTokens} tok · ${res.durationMs}ms）'
                                                : '探测失败：${res.error}',
                                          ),
                                        ),
                                      );
                                    }
                                  }),
                                ),
                      ),
                    ],
                  ],
                ),
        ),
        const SizedBox(height: 14),

        // 2. 跨设备逻辑项目
        DashboardCard(
          title: '逻辑项目（${projects.length}）',
          subtitle: '支持自动路由按需切换与 ?project=<id> 严格隔离，本机路径由单机覆写映射',
          trailing: desktopEdit
              ? FilledButton.tonalIcon(
                  onPressed: () async {
                    final created = await showMcpProjectEditorSheet(context);
                    if (created != null) {
                      await repo.upsertProject(created);
                    }
                  },
                  icon: const Icon(Icons.create_new_folder_outlined, size: 16),
                  label: const Text('新建项目', style: TextStyle(fontSize: 12)),
                )
              : null,
          child: projects.isEmpty
              ? const EmptyState(
                  compact: true,
                  icon: Icons.folder_copy_outlined,
                  title: '暂无逻辑项目',
                  subtitle: '将项目专属工具按项目分组，可显著减少每次对话的上下文工具词元占用',
                )
              : Column(
                  children: [
                    for (var i = 0; i < projects.length; i++) ...[
                      if (i > 0) Divider(height: 20, color: c.divider),
                      _ProjectRow(
                        project: projects[i],
                        desktopEdit: desktopEdit,
                        onEdit: () async {
                          final updated = await showMcpProjectEditorSheet(
                            context,
                            initial: projects[i],
                          );
                          if (updated != null) {
                            await repo.upsertProject(updated);
                          }
                        },
                        onDelete: () =>
                            unawaited(repo.deleteProject(projects[i].id)),
                        onAddUpstream: () async {
                          final u = await showMcpUpstreamEditorSheet(
                            context,
                            scope: projects[i].id,
                            sheetTitle: '添加项目专属服务 · ${projects[i].name}',
                          );
                          if (u != null) {
                            await repo.upsertProjectUpstream(projects[i].id, u);
                          }
                        },
                        onDeleteUpstream: (uid) => unawaited(
                          repo.deleteProjectUpstream(projects[i].id, uid),
                        ),
                      ),
                    ],
                  ],
                ),
        ),
        const SizedBox(height: 14),

        // 3. 加密密钥库（脱敏展示，绝不回显明文）
        DashboardCard(
          title: '加密密钥库（${secrets.length}）',
          subtitle: 'AES-256-GCM 落盘加密；列表仅展示脱敏提示，绝不回显明文',
          trailing: desktopEdit
              ? FilledButton.tonalIcon(
                  onPressed: () async {
                    final res = await showMcpSecretEditorSheet(
                      context,
                      machines: state.machines,
                    );
                    if (res != null) {
                      await repo.upsertSecret(res.name, res.req);
                    }
                  },
                  icon: const Icon(Icons.key_rounded, size: 16),
                  label: const Text('新建密钥', style: TextStyle(fontSize: 12)),
                )
              : null,
          child: secrets.isEmpty
              ? Text(
                  '暂无托管密钥。在桌面端添加后，可在服务模板中通过 \${secret:NAME} 安全引用。',
                  style: TextStyle(fontSize: 12.5, color: c.textTertiary),
                )
              : Column(
                  children: [
                    for (var i = 0; i < secrets.length; i++) ...[
                      if (i > 0) Divider(height: 16, color: c.divider),
                      Row(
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
                                      secrets[i].name,
                                      style: qingyaMonoStyle(
                                        size: 13,
                                        weight: FontWeight.w600,
                                        color: c.textPrimary,
                                        tabular: false,
                                      ),
                                    ),
                                    McpTagPill(
                                      label: secrets[i].maskedHint,
                                      color: c.done,
                                      background: c.doneSoft,
                                      mono: true,
                                    ),
                                    McpTagPill(
                                      label: secrets[i].isGlobal
                                          ? '全局'
                                          : secrets[i].scope,
                                      color: c.textSecondary,
                                      background: c.surfaceSubtle,
                                    ),
                                  ],
                                ),
                                if (secrets[i].description.isNotEmpty) ...[
                                  const SizedBox(height: 3),
                                  Text(
                                    secrets[i].description,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: c.textTertiary,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          if (desktopEdit) ...[
                            TextButton(
                              onPressed: () async {
                                final res = await showMcpSecretEditorSheet(
                                  context,
                                  existing: secrets[i],
                                  machines: state.machines,
                                );
                                if (res != null) {
                                  await repo.upsertSecret(res.name, res.req);
                                }
                              },
                              child: const Text('更新值'),
                            ),
                            IconButton(
                              tooltip: '删除密钥',
                              onPressed: () => unawaited(
                                repo.deleteSecret(
                                  secrets[i].name,
                                  scope: secrets[i].scope,
                                ),
                              ),
                              icon: Icon(
                                Icons.delete_outline_rounded,
                                size: 18,
                                color: c.confirm,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ],
                ),
        ),
        const SizedBox(height: 14),

        // 4. 多命名入口令牌
        DashboardCard(
          title: '网关入口令牌（${tokens.length}）',
          subtitle: '用于本地回环 Bearer 鉴权，可绑定客户端类型以命中专属工具覆写',
          trailing: desktopEdit
              ? FilledButton.tonalIcon(
                  onPressed: () async {
                    final req = await showMcpTokenEditorSheet(
                      context,
                      machines: state.machines,
                    );
                    if (req == null) return;
                    final created = await repo.createEntryToken(req);
                    if (context.mounted && created != null) {
                      await showMcpTokenOnceDialog(context, token: created);
                    }
                  },
                  icon: const Icon(Icons.vpn_key_outlined, size: 16),
                  label: const Text('新建令牌', style: TextStyle(fontSize: 12)),
                )
              : null,
          child: tokens.isEmpty
              ? Text(
                  '服务端在启用网关时会自动签发默认入口令牌。',
                  style: TextStyle(fontSize: 12.5, color: c.textTertiary),
                )
              : Column(
                  children: [
                    for (var i = 0; i < tokens.length; i++) ...[
                      if (i > 0) Divider(height: 16, color: c.divider),
                      Row(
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
                                      tokens[i].name,
                                      style: TextStyle(
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w600,
                                        color: c.textPrimary,
                                      ),
                                    ),
                                    McpTagPill(
                                      label: tokens[i].tokenSuffix,
                                      color: c.textSecondary,
                                      background: c.surfaceSubtle,
                                      mono: true,
                                    ),
                                    if (tokens[i].isDefault)
                                      McpTagPill(
                                        label: '默认',
                                        color: c.primary,
                                        background: c.primarySoft,
                                      ),
                                    if (tokens[i].clientKind.isNotEmpty)
                                      McpTagPill(
                                        label: mcpClientDisplayName(
                                          tokens[i].clientKind,
                                        ),
                                        color: c.agentOpencode,
                                        background: c.agentOpencodeSoft,
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  '更新于 ${formatRelativeTime(tokens[i].updatedAt, empty: '刚刚')}'
                                  '${tokens[i].machineId.isNotEmpty ? ' · 限定设备 ${tokens[i].machineId}' : ' · 跨设备通用'}',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: c.textTertiary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (desktopEdit) ...[
                            TextButton(
                              onPressed: () async {
                                final revealed =
                                    await repo.revealEntryToken(tokens[i].id);
                                if (context.mounted && revealed != null) {
                                  await showMcpTokenOnceDialog(
                                    context,
                                    token: revealed,
                                    title: '查看入口令牌 · ${tokens[i].name}',
                                  );
                                }
                              },
                              child: const Text('查看'),
                            ),
                            TextButton(
                              onPressed: () async {
                                final rotated =
                                    await repo.rotateEntryToken(tokens[i].id);
                                if (context.mounted && rotated != null) {
                                  await showMcpTokenOnceDialog(
                                    context,
                                    token: rotated,
                                    title: '令牌已轮换 · ${tokens[i].name}',
                                  );
                                }
                              },
                              child: const Text('轮换'),
                            ),
                            if (!tokens[i].isDefault)
                              IconButton(
                                tooltip: '删除令牌',
                                onPressed: () => unawaited(
                                  repo.deleteEntryToken(tokens[i].id),
                                ),
                                icon: Icon(
                                  Icons.delete_outline_rounded,
                                  size: 18,
                                  color: c.confirm,
                                ),
                              ),
                          ],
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

class _UpstreamTemplateRow extends StatelessWidget {
  const _UpstreamTemplateRow({
    required this.template,
    required this.desktopEdit,
    required this.onToggle,
    required this.onEdit,
    required this.onDelete,
    this.onTest,
  });

  final MCPUpstreamTemplate template;
  final bool desktopEdit;
  final ValueChanged<bool> onToggle;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final VoidCallback? onTest;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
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
                        template.displayTitle,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                      McpTagPill(
                        label: mcpTransportLabel(template.transport),
                        color: template.isRemote ? c.primary : c.agentCodex,
                        background: template.isRemote
                            ? c.primarySoft
                            : c.agentCodexSoft,
                        mono: true,
                      ),
                      McpTagPill(
                        label: mcpShareScopeLabel(template.effectiveShareScope),
                        color: c.textSecondary,
                        background: c.surfaceSubtle,
                      ),
                      if (template.managed?.enabled == true)
                        McpTagPill(
                          label: '本地托管 · ${template.managed!.runtime}',
                          color: c.done,
                          background: c.doneSoft,
                        ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    template.isRemote
                        ? template.url
                        : '${template.command} ${template.args.join(' ')}'.trim(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: qingyaMonoStyle(size: 11.5, color: c.textTertiary),
                  ),
                ],
              ),
            ),
            Switch.adaptive(value: template.enabled, onChanged: onToggle),
          ],
        ),
        if (desktopEdit) ...[
          const SizedBox(height: 6),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              if (onTest != null)
                TextButton.icon(
                  onPressed: onTest,
                  icon: const Icon(Icons.network_check_rounded, size: 15),
                  label: const Text('探测', style: TextStyle(fontSize: 12)),
                ),
              TextButton.icon(
                onPressed: onEdit,
                icon: const Icon(Icons.edit_outlined, size: 15),
                label: const Text('编辑', style: TextStyle(fontSize: 12)),
              ),
              TextButton.icon(
                onPressed: onDelete,
                icon: Icon(Icons.delete_outline_rounded, size: 15, color: c.confirm),
                label: Text('删除', style: TextStyle(fontSize: 12, color: c.confirm)),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

class _ProjectRow extends StatelessWidget {
  const _ProjectRow({
    required this.project,
    required this.desktopEdit,
    required this.onEdit,
    required this.onDelete,
    required this.onAddUpstream,
    required this.onDeleteUpstream,
  });

  final MCPProject project;
  final bool desktopEdit;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final VoidCallback onAddUpstream;
  final ValueChanged<String> onDeleteUpstream;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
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
                        project.name,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                      McpTagPill(
                        label: '?project=${project.id}',
                        color: c.primary,
                        background: c.primarySoft,
                        mono: true,
                      ),
                      if (project.disabledTools.isNotEmpty)
                        McpTagPill(
                          label: '禁用 ${project.disabledTools.length} 工具',
                          color: c.working,
                          background: c.workingSoft,
                        ),
                    ],
                  ),
                  if (project.description.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(
                      project.description,
                      style: TextStyle(fontSize: 12, color: c.textSecondary),
                    ),
                  ],
                ],
              ),
            ),
            if (desktopEdit) ...[
              IconButton(
                tooltip: '添加项目服务',
                onPressed: onAddUpstream,
                icon: const Icon(Icons.add_circle_outline_rounded, size: 18),
              ),
              IconButton(
                tooltip: '编辑项目',
                onPressed: onEdit,
                icon: const Icon(Icons.edit_outlined, size: 18),
              ),
              IconButton(
                tooltip: '删除项目',
                onPressed: onDelete,
                icon: Icon(Icons.delete_outline_rounded, size: 18, color: c.confirm),
              ),
            ],
          ],
        ),
        if (project.upstreams.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              for (final u in project.upstreams)
                InputChip(
                  label: Text(
                    '${u.displayTitle} (${mcpTransportLabel(u.transport)})',
                    style: const TextStyle(fontSize: 11.5),
                  ),
                  onDeleted: desktopEdit ? () => onDeleteUpstream(u.id) : null,
                ),
            ],
          ),
        ],
      ],
    );
  }
}
