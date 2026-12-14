import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../data/models/skill_models.dart';
import '../../../data/repo/skill_repository.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import '../common/dashboard_card.dart';
import '../common/desktop_only_hint_card.dart';
import '../mcp/mcp_common_widgets.dart';
import '../prototype_widgets.dart';
import '../workspace/workspace_navigation.dart';
import 'skills_discover_tab.dart';

/// 桌面与移动端技能管理能力边界（严格对齐 MCP 网关）：
/// - 桌面宽屏（>= 720）：开放安装、去重导入、冲突覆盖、自定义目录、私有源与删除
/// - 手机窄屏（< 720）：仅开放只读浏览（SKILL.md 与文件清单）、按代理启停开关、触发同步与更新查看
bool isSkillDesktopEditMode(BuildContext context) =>
    isMcpDesktopEditMode(context);

/// 统一跳转到技能管理页面（桌面切入 `/skills`，手机推入 `/mobile-skills`；代理目录已并入共用「代理」页）。
void navigateToSkills(
  BuildContext context,
  WidgetRef ref, {
  String? machineId,
  int? tabIndex,
}) {
  if (tabIndex == kSkillTabAgents) {
    navigateToAgents(context, ref, machineId: machineId);
    return;
  }
  if (machineId != null && machineId.trim().isNotEmpty) {
    syncWorkspaceMachineSelection(ref, machineId);
  }
  if (tabIndex != null) {
    ref.read(skillTabProvider.notifier).state =
        tabIndex.clamp(kSkillTabLibrary, kSkillTabDiscover);
  }
  final wide = isWideLayout(context);
  final params = <String, String>{
    if (machineId != null && machineId.trim().isNotEmpty)
      'machine': machineId.trim(),
    if (tabIndex != null)
      'tab': switch (tabIndex.clamp(kSkillTabLibrary, kSkillTabDiscover)) {
        kSkillTabDiscover => 'discover',
        _ => 'library',
      },
  };
  final query = params.isEmpty
      ? ''
      : '?${params.entries.map((e) => '${e.key}=${Uri.encodeQueryComponent(e.value)}').join('&')}';
  if (wide) {
    context.go('/skills$query');
  } else {
    context.push('/mobile-skills$query');
  }
}

/// 统一跳转到设置页的「技能管理」二级分组。
void navigateToSkillSettings(BuildContext context) {
  final wide = isWideLayout(context);
  if (wide) {
    context.go('/settings?section=skills');
  } else {
    context.push('/mobile-settings?section=skills');
  }
}

/// 合并技能服务端设备列表与监控中心已知设备，确保尚未首次上报技能的设备也能出现在切换器中。
/// 当监控中心已提供权威设备列表（[statusMachines] 非空或 [restrictToStatusMachines] 为真）时，自动过滤已删除设备的残留状态。
List<SkillMachineStatus> collectKnownSkillMachines(
  SkillState skillState,
  List<Machine> statusMachines, {
  bool restrictToStatusMachines = false,
  bool filterByStatusMachines = true,
}) {
  final allowedIds = (filterByStatusMachines &&
          (restrictToStatusMachines || statusMachines.isNotEmpty))
      ? {for (final sm in statusMachines) sm.machineId}
      : null;
  final map = <String, SkillMachineStatus>{};
  for (final m in skillState.machines) {
    if (allowedIds != null && !allowedIds.contains(m.machineId)) continue;
    map[m.machineId] = m;
  }
  for (final sm in statusMachines) {
    final existing = map[sm.machineId];
    if (existing == null) {
      map[sm.machineId] = SkillMachineStatus(
        machineId: sm.machineId,
        machineName: sm.machineName,
        platform: sm.platform,
        online: sm.online,
        syncState: kSkillSyncStateSynced,
      );
    } else {
      map[sm.machineId] = existing.copyWith(
        machineName: existing.machineName.isEmpty
            ? sm.machineName
            : existing.machineName,
        platform: existing.platform.isEmpty ? sm.platform : existing.platform,
        online: sm.online || existing.online,
      );
    }
  }
  final list = map.values.toList();
  list.sort((a, b) {
    if (a.online != b.online) return a.online ? -1 : 1;
    return a.displayName.compareTo(b.displayName);
  });
  return list;
}

/// 复制技能路径或文本并给出轻提示。
void copySkillText(BuildContext context, String label, String value) {
  Clipboard.setData(ClipboardData(text: value));
  ScaffoldMessenger.maybeOf(context)
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text('已复制$label')));
}

/// 根据技能标识、名称与描述返回克制统一的语义图标（技能库与技能市场共用）。
IconData skillSemanticIcon(String slug, String name, String description) {
  final key = '$slug $name $description'.toLowerCase();
  if (key.contains('git') || key.contains('commit') || key.contains('review')) {
    return Icons.account_tree_outlined;
  }
  if (key.contains('ssh') ||
      key.contains('shell') ||
      key.contains('cli') ||
      key.contains('docker') ||
      key.contains('azure') ||
      key.contains('deploy') ||
      key.contains('terminal')) {
    return Icons.terminal_rounded;
  }
  if (key.contains('ui') ||
      key.contains('ux') ||
      key.contains('frontend') ||
      key.contains('design') ||
      key.contains('css') ||
      key.contains('react') ||
      key.contains('web')) {
    return Icons.palette_outlined;
  }
  if (key.contains('image') || key.contains('photo') || key.contains('svg')) {
    return Icons.image_outlined;
  }
  if (key.contains('search') ||
      key.contains('browser') ||
      key.contains('crawl') ||
      key.contains('explore')) {
    return Icons.travel_explore_rounded;
  }
  if (key.contains('note') ||
      key.contains('doc') ||
      key.contains('echo') ||
      key.contains('write') ||
      key.contains('markdown')) {
    return Icons.edit_note_rounded;
  }
  if (key.contains('security') ||
      key.contains('guard') ||
      key.contains('audit') ||
      key.contains('rbac')) {
    return Icons.shield_outlined;
  }
  if (key.contains('code') ||
      key.contains('arch') ||
      key.contains('test') ||
      key.contains('grill')) {
    return Icons.code_rounded;
  }
  return Icons.auto_awesome_outlined;
}

/// 作用域徽章（全设备同步 / 仅本机 / 项目级）。
/// 全设备同步作为常态使用中性灰底，仅本机与项目级使用语义浅色区分。
class SkillScopePill extends StatelessWidget {
  const SkillScopePill({super.key, required this.scope});

  final String scope;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final (Color fg, Color bg) = switch (scope.trim().toLowerCase()) {
      kSkillScopeDeviceLocal => (c.device, c.deviceSoft),
      kSkillScopeProject => (c.working, c.workingSoft),
      _ => (c.textSecondary, c.surfaceSubtle),
    };
    return McpTagPill(label: skillScopeLabel(scope), color: fg, background: bg);
  }
}

/// 设备技能同步状态徽章。
class SkillSyncStatePill extends StatelessWidget {
  const SkillSyncStatePill({super.key, required this.syncState});

  final String syncState;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final (Color fg, Color bg) = switch (syncState.trim().toLowerCase()) {
      kSkillSyncStateSynced => (c.done, c.doneSoft),
      kSkillSyncStatePending => (c.working, c.workingSoft),
      kSkillSyncStateConflict || kSkillSyncStateError => (
          c.confirm,
          c.confirmSoft,
        ),
      _ => (c.textTertiary, c.surfaceSubtle),
    };
    return McpTagPill(
      label: skillSyncStateLabel(syncState),
      color: fg,
      background: bg,
    );
  }
}

/// 静态安全审计分级徽章（通过 / 低危 / 中危 / 高危）。
class SkillAuditBadge extends StatelessWidget {
  const SkillAuditBadge({
    super.key,
    required this.audit,
    this.hideWhenClean = false,
  });

  final SkillAuditSummary audit;
  final bool hideWhenClean;

  @override
  Widget build(BuildContext context) {
    final level = audit.riskLevel.trim().toLowerCase();
    if (hideWhenClean &&
        (level.isEmpty || level == kSkillAuditSeverityNone) &&
        !audit.hasFindings) {
      return const SizedBox.shrink();
    }
    final c = context.qingya;
    final (Color fg, Color bg, IconData icon) = switch (level) {
      kSkillAuditSeverityHigh => (
          c.confirm,
          c.confirmSoft,
          Icons.gpp_bad_outlined,
        ),
      kSkillAuditSeverityMedium => (
          c.working,
          c.workingSoft,
          Icons.shield_outlined,
        ),
      kSkillAuditSeverityLow => (
          c.primary,
          c.primarySoft,
          Icons.verified_user_outlined,
        ),
      _ => (c.done, c.doneSoft, Icons.verified_user_outlined),
    };
    return McpTagPill(
      label: skillAuditSeverityLabel(level),
      color: fg,
      background: bg,
      icon: icon,
    );
  }
}

/// 分发模式徽章（自适应 / 软链 / 目录联接 / 受管副本）。
class SkillDeployModePill extends StatelessWidget {
  const SkillDeployModePill({super.key, required this.mode});

  final String mode;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final m = mode.trim().toLowerCase();
    final isCopy = m == kSkillDeployModeCopy;
    return McpTagPill(
      label: skillDeployModeLabel(m),
      color: isCopy ? c.working : c.textSecondary,
      background: isCopy ? c.workingSoft : c.surfaceSubtle,
      icon: isCopy ? Icons.file_copy_outlined : Icons.link_rounded,
    );
  }
}

/// 代理运行环境标签（Orca / WSL / 项目 / 自定义）。
class SkillEnvironmentPill extends StatelessWidget {
  const SkillEnvironmentPill({
    super.key,
    required this.environment,
    this.accountLabel = '',
  });

  final String environment;
  final String accountLabel;

  @override
  Widget build(BuildContext context) {
    final env = environment.trim().toLowerCase();
    if (env.isEmpty || env == kSkillClientEnvNative) {
      return const SizedBox.shrink();
    }
    final c = context.qingya;
    final (Color fg, Color bg) = switch (env) {
      kSkillClientEnvOrca => (c.primary, c.primarySoft),
      kSkillClientEnvWSL => (c.agentOpencode, c.agentOpencodeSoft),
      kSkillClientEnvProject => (c.working, c.workingSoft),
      _ => (c.textSecondary, c.surfaceSubtle),
    };
    final base = skillClientEnvLabel(env);
    final label = accountLabel.trim().isNotEmpty ? '$base · $accountLabel' : base;
    return McpTagPill(label: label, color: fg, background: bg);
  }
}

/// 多机待同步 / 冲突警示飘条。
class SkillPendingSyncBanner extends StatelessWidget {
  const SkillPendingSyncBanner({
    super.key,
    required this.conflictCount,
    required this.pendingCount,
    required this.onSync,
    this.busy = false,
  });

  final int conflictCount;
  final int pendingCount;
  final VoidCallback onSync;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    if (conflictCount <= 0 && pendingCount <= 0) {
      return const SizedBox.shrink();
    }
    final c = context.qingya;
    final hasConflict = conflictCount > 0;
    final fg = hasConflict ? c.confirm : c.working;
    final bg = hasConflict ? c.confirmSoft : c.workingSoft;
    final message = hasConflict
        ? '检测到 $conflictCount 处技能目录冲突（Fail-Closed 已暂停覆盖），请在技能详情中人工裁决'
        : '有 $pendingCount 台设备待同步最新技能配置';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
      ),
      child: Row(
        children: [
          Icon(
            hasConflict
                ? Icons.warning_amber_rounded
                : Icons.sync_rounded,
            size: 16,
            color: fg,
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: fg,
              ),
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: busy ? null : onSync,
            style: TextButton.styleFrom(
              foregroundColor: fg,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              minimumSize: const Size(0, 32),
            ),
            child: const Text(
              '立即同步',
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}

/// 设备详情页中的技能管理摘要卡片（与 `DeviceMcpGatewayCard` 视觉同源）。
class DeviceSkillsCard extends ConsumerStatefulWidget {
  const DeviceSkillsCard({
    super.key,
    required this.machine,
  });

  final Machine machine;

  @override
  ConsumerState<DeviceSkillsCard> createState() => _DeviceSkillsCardState();
}

class _DeviceSkillsCardState extends ConsumerState<DeviceSkillsCard> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final cur = ref.read(skillRepositoryProvider);
      if (!cur.initialized && !cur.loading) {
        unawaited(ref.read(skillRepositoryProvider.notifier).ensureInitialized());
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final skillState = ref.watch(skillRepositoryProvider);
    final status = skillState.statusFor(widget.machine.machineId);

    return DashboardCard(
      title: '技能管理',
      subtitle: status == null
          ? '尚未上报本机技能目录状态'
          : (status.centralStoreDir.isNotEmpty
              ? '${status.centralStoreDir} · 配置 v${status.configVersion}'
              : '配置 v${status.configVersion}'),
      trailing: TextButton.icon(
        onPressed: () {
          final stack = QingyaDrawerStack.maybeOf(context);
          if (stack != null) stack.closeAll();
          navigateToSkills(
            context,
            ref,
            machineId: widget.machine.machineId,
            tabIndex: kSkillTabLibrary,
          );
        },
        style: TextButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          minimumSize: const Size(0, 30),
        ),
        icon: const Icon(Icons.auto_awesome_outlined, size: 15),
        label: const Text('管理技能 ›', style: TextStyle(fontSize: 12)),
      ),
      child: status == null
          ? Text(
              '前往技能管理页扫描并纳管该设备上各编码代理的技能目录。',
              style: TextStyle(fontSize: 12.5, color: c.textTertiary),
            )
          : Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                SkillSyncStatePill(syncState: status.syncState),
                McpTagPill(
                  label: '已纳管 ${status.managedSkillCount}',
                  color: c.primary,
                  background: c.primarySoft,
                ),
                McpTagPill(
                  label: '已部署 ${status.deployedCount}',
                  color: c.textSecondary,
                  background: c.surfaceSubtle,
                ),
                if (status.unmanagedCount > 0)
                  McpTagPill(
                    label: '未纳管 ${status.unmanagedCount}',
                    color: c.working,
                    background: c.workingSoft,
                  ),
                if (status.hasConflicts)
                  McpTagPill(
                    label: '冲突 ${status.conflictCount}',
                    color: c.confirm,
                    background: c.confirmSoft,
                  ),
              ],
            ),
    );
  }
}

/// 为设置主页「技能管理」入口生成实时摘要副标题。
String buildSkillSettingsSummary(SkillState skillState) {
  if (!skillState.initialized && skillState.config == null) {
    return '在线市场开关、定期检测、默认分发策略与安全审计';
  }
  final s = skillState.settings;
  final parts = <String>[
    '默认${skillDeployModeLabel(s.defaultDeployMode)}',
    s.enablePublicMarkets ? '在线市场开启' : '离线模式',
    s.autoCheckUpdates ? '自动检更新' : '手动检更新',
  ];
  return parts.join(' · ');
}

/// 纳入全站设置页二级子页的「技能管理」设置视图。
class SkillSettingsSection extends ConsumerStatefulWidget {
  const SkillSettingsSection({super.key});

  @override
  ConsumerState<SkillSettingsSection> createState() =>
      _SkillSettingsSectionState();
}

class _SkillSettingsSectionState extends ConsumerState<SkillSettingsSection> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(ref.read(skillRepositoryProvider.notifier).ensureInitialized());
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final state = ref.watch(skillRepositoryProvider);
    final repo = ref.read(skillRepositoryProvider.notifier);
    final settings = state.settings;
    final desktopEdit = isSkillDesktopEditMode(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!desktopEdit) ...[
          const QingyaDesktopOnlyHintCard(
            compact: true,
            title: '策略编辑建议在桌面端操作',
            message: '可在此查看技能分发与隐私开关；自定义目录与私有 Git 源管理请在轻芽桌面端操作。',
          ),
          const SizedBox(height: 12),
        ],
        const QingyaSectionCaption('分发与落盘策略'),
        QingyaGroupCard(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '默认分发模式',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                            color: c.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '自适应模式会按平台自动降级，并对 Antigravity / OpenCode / WSL 强制使用受管副本。',
                          style: TextStyle(
                            fontSize: 12,
                            color: c.textTertiary,
                            height: 1.4,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  SegmentedToggle<String>(
                    compact: true,
                    value: settings.defaultDeployMode,
                    options: const [
                      (kSkillDeployModeAuto, '自适应'),
                      (kSkillDeployModeSymlink, '软链'),
                      (kSkillDeployModeCopy, '副本'),
                    ],
                    onChanged: (mode) => unawaited(
                      repo.updateSettings(
                        settings.copyWith(defaultDeployMode: mode),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Divider(height: 1, indent: 16, endIndent: 16, color: c.divider),
            _SkillSettingsSwitchRow(
              value: settings.syncUniversalGlobalDir,
              title: '同步通用共享目录 (~/.agents/skills)',
              subtitle: '开启后向共读该标准目录的编码代理同步全局技能。',
              onChanged: (v) => unawaited(
                repo.updateSettings(
                  settings.copyWith(syncUniversalGlobalDir: v),
                  optimistic: true,
                  syncMachineSnapshots: true,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 18),
        const QingyaSectionCaption('市场检索与更新隐私'),
        QingyaGroupCard(
          children: [
            _SkillSettingsSwitchRow(
              value: settings.enablePublicMarkets,
              title: '启用在线公开技能市场检索',
              subtitle: '关闭后服务端将禁用外部市场代理请求，适合内网或严格隐私环境。',
              onChanged: (v) => unawaited(
                repo.updateSettings(
                  settings.copyWith(enablePublicMarkets: v),
                  optimistic: true,
                ),
              ),
            ),
            if (settings.enablePublicMarkets) ...[
              Divider(height: 1, indent: 16, endIndent: 16, color: c.divider),
              _SkillSettingsSwitchRow(
                value: settings.enableSkillsSh,
                title: 'skills.sh 市场索引',
                onChanged: (v) => unawaited(
                  repo.updateSettings(
                    settings.copyWith(enableSkillsSh: v),
                    optimistic: true,
                  ),
                ),
              ),
              Divider(height: 1, indent: 16, endIndent: 16, color: c.divider),
              _SkillSettingsSwitchRow(
                value: settings.enableClawHub,
                title: 'ClawHub 市场索引',
                onChanged: (v) => unawaited(
                  repo.updateSettings(
                    settings.copyWith(enableClawHub: v),
                    optimistic: true,
                  ),
                ),
              ),
            ],
            Divider(height: 1, indent: 16, endIndent: 16, color: c.divider),
            _SkillSettingsSwitchRow(
              value: settings.autoCheckUpdates,
              title: '定期自动检测上游技能更新',
              subtitle: '默认关闭，仅在手动点击「检查更新」时发起远端校验，避免意外外网请求。',
              onChanged: (v) => unawaited(
                repo.updateSettings(
                  settings.copyWith(autoCheckUpdates: v),
                  optimistic: true,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 18),
        const QingyaSectionCaption('静态安全审计'),
        QingyaGroupCard(
          children: [
            _SkillSettingsSwitchRow(
              value: settings.blockHighRiskByDefault,
              title: '默认拦截高危安全审计项',
              subtitle: '发现隐藏双向字符、管道执行或敏感路径外传特征时必须人工二次确认放行。',
              onChanged: (v) => unawaited(
                repo.updateSettings(
                  settings.copyWith(blockHighRiskByDefault: v),
                  optimistic: true,
                ),
              ),
            ),
            Divider(height: 1, indent: 16, endIndent: 16, color: c.divider),
            Material(
              type: MaterialType.transparency,
              child: InkWell(
                onTap: () => navigateToSkills(context, ref),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 13,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.auto_awesome_outlined,
                        size: 20,
                        color: c.primary,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '前往技能管理工作台',
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w500,
                                color: c.textPrimary,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '共 ${state.skills.length} 个托管技能 · ${state.machines.length} 台设备',
                              style: TextStyle(
                                fontSize: 12,
                                color: c.textTertiary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 18,
                        color: c.textTertiary,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 18),
        Row(
          children: [
            const Expanded(child: QingyaSectionCaption('自定义私有 Git 源')),
            if (desktopEdit)
              McpSoftActionButton(
                label: '添加私有源',
                icon: Icons.add_rounded,
                compact: true,
                onTap: () => unawaited(
                  showSkillSourceEditorSheet(
                    context,
                    machines: state.machines,
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 6),
        QingyaGroupCard(
          children: state.sources.isEmpty
              ? [
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 14,
                    ),
                    child: Text(
                      '尚未配置私有 Git 技能仓库。添加后可在「添加技能」弹窗中一键拉取内网或私有技能。',
                      style: TextStyle(fontSize: 12.5, color: c.textTertiary),
                    ),
                  ),
                ]
              : [
                  for (var i = 0; i < state.sources.length; i++) ...[
                    if (i > 0)
                      Divider(
                        height: 1,
                        indent: 16,
                        endIndent: 16,
                        color: c.divider,
                      ),
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 12,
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
                                      state.sources[i].name,
                                      style: TextStyle(
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w600,
                                        color: c.textPrimary,
                                      ),
                                    ),
                                    if (state.sources[i].allowPrivateNet)
                                      McpTagPill(
                                        label: '内网源',
                                        color: c.textSecondary,
                                        background: c.surfaceSubtle,
                                      ),
                                    if (state.sources[i].secretName.isNotEmpty)
                                      McpTagPill(
                                        label:
                                            '密钥 ${state.sources[i].secretName}',
                                        color: c.textSecondary,
                                        background: c.surfaceSubtle,
                                        mono: true,
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  state.sources[i].repoUrl,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: qingyaMonoStyle(
                                    size: 11.5,
                                    color: c.textTertiary,
                                    tabular: false,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (desktopEdit) ...[
                            IconButton(
                              tooltip: '编辑私有源',
                              visualDensity: VisualDensity.compact,
                              onPressed: () => unawaited(
                                showSkillSourceEditorSheet(
                                  context,
                                  existing: state.sources[i],
                                  machines: state.machines,
                                ),
                              ),
                              icon: Icon(
                                Icons.edit_outlined,
                                size: 16,
                                color: c.textSecondary,
                              ),
                            ),
                            IconButton(
                              tooltip: '删除私有源',
                              visualDensity: VisualDensity.compact,
                              onPressed: () async {
                                final ok = await showMcpConfirmDialog(
                                  context,
                                  title: '删除私有 Git 源',
                                  message:
                                      '确定删除私有源「${state.sources[i].name}」吗？已安装技能不会被删除。',
                                  confirmLabel: '确认删除',
                                  danger: true,
                                );
                                if (ok) {
                                  await repo.deleteSource(state.sources[i].id);
                                }
                              },
                              icon: Icon(
                                Icons.delete_outline_rounded,
                                size: 16,
                                color: c.confirm,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ],
        ),
      ],
    );
  }
}

class _SkillSettingsSwitchRow extends StatelessWidget {
  const _SkillSettingsSwitchRow({
    required this.value,
    required this.title,
    this.subtitle = '',
    required this.onChanged,
  });

  final bool value;
  final String title;
  final String subtitle;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 11, 12, 11),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                    color: c.textPrimary,
                  ),
                ),
                if (subtitle.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.4,
                      color: c.textTertiary,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 12),
          Switch.adaptive(value: value, onChanged: onChanged),
        ],
      ),
    );
  }
}
