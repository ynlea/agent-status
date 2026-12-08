import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../domain/mcp_models.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';

/// 桌面与移动端能力边界判定：
/// - 桌面宽屏（>= 720）：开放全部 Phase 1 + Phase 2 配置编辑、密钥/令牌管理与客户端接入能力
/// - 手机窄屏（< 720）：收口为状态查看、启停开关、配置同步、托管服务休眠/唤醒、脱敏调用明细与重放
bool isMcpDesktopEditMode(BuildContext context) {
  return isWideLayout(context);
}

/// 统一跳转到 MCP 网关页面（桌面切入侧栏分支 `/gateway`，手机推入独立顶层路由 `/mobile-gateway`）。
void navigateToMcpGateway(
  BuildContext context,
  WidgetRef ref, {
  String? machineId,
  int? tabIndex,
}) {
  if (machineId != null && machineId.trim().isNotEmpty) {
    ref.read(mcpSelectedMachineIdProvider.notifier).state = machineId.trim();
  }
  if (tabIndex != null) {
    ref.read(mcpGatewayTabProvider.notifier).state = tabIndex.clamp(0, 4);
  }
  final wide = isWideLayout(context);
  final q = (machineId != null && machineId.trim().isNotEmpty)
      ? '?machine=${Uri.encodeQueryComponent(machineId.trim())}'
      : '';
  if (wide) {
    context.go('/gateway$q');
  } else {
    context.push('/mobile-gateway$q');
  }
}

/// 手机端复杂编辑区域的优雅收口提示卡。
class McpDesktopOnlyHintCard extends StatelessWidget {
  const McpDesktopOnlyHintCard({
    super.key,
    this.title = '请在轻芽桌面端进行编辑配置',
    this.subtitle = '手机端支持查看运行状态、启停开关、休眠唤醒与调用重放；模板表单、单机路径覆写、加密密钥与客户端写入请在桌面端操作。',
    this.compact = false,
  });

  final String title;
  final String subtitle;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 12 : 14,
        vertical: compact ? 10 : 12,
      ),
      decoration: BoxDecoration(
        color: c.primarySoft,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(color: c.primary.withValues(alpha: 0.22)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            Icons.desktop_windows_rounded,
            size: compact ? 16 : 18,
            color: c.primary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: compact ? 12.5 : 13,
                    fontWeight: FontWeight.w600,
                    color: c.primary,
                  ),
                ),
                if (subtitle.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: 11.5,
                      height: 1.45,
                      color: c.textSecondary,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 通用柔和胶囊徽章。
class McpTagPill extends StatelessWidget {
  const McpTagPill({
    super.key,
    required this.label,
    required this.color,
    required this.background,
    this.icon,
    this.mono = false,
  });

  final String label;
  final Color color;
  final Color background;
  final IconData? icon;
  final bool mono;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 12, color: color),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: mono
                  ? qingyaMonoStyle(size: 11, weight: FontWeight.w600, color: color)
                  : TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: color,
                      fontFeatures: kTabularFigures,
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 单机网关运行状态徽章。
class McpGatewayStatePill extends StatelessWidget {
  const McpGatewayStatePill({super.key, required this.state});

  final String state;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final (Color fg, Color bg) = switch (state.trim().toLowerCase()) {
      kMCPGatewayStateRunning => (c.done, c.doneSoft),
      kMCPGatewayStateDraining => (c.working, c.workingSoft),
      kMCPGatewayStatePortConflict || kMCPGatewayStateError => (
          c.confirm,
          c.confirmSoft,
        ),
      _ => (c.textTertiary, c.surfaceSubtle),
    };
    return McpTagPill(
      label: mcpGatewayStateLabel(state),
      color: fg,
      background: bg,
    );
  }
}

/// 上游五态健康 / 生命周期徽章。
class McpHealthPill extends StatelessWidget {
  const McpHealthPill({
    super.key,
    required this.health,
    this.lifecycleState = '',
  });

  final String health;
  final String lifecycleState;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final lc = lifecycleState.trim().toLowerCase();
    if (lc == kMCPLifecycleSleeping || lc == kMCPLifecycleStarting) {
      return McpTagPill(
        label: mcpLifecycleStateLabel(lc),
        color: lc == kMCPLifecycleSleeping ? c.primary : c.working,
        background: lc == kMCPLifecycleSleeping ? c.primarySoft : c.workingSoft,
        icon: lc == kMCPLifecycleSleeping
            ? Icons.bedtime_outlined
            : Icons.hourglass_top_rounded,
      );
    }
    final (Color fg, Color bg) = switch (health.trim().toLowerCase()) {
      kMCPUpstreamHealthRunning => (c.done, c.doneSoft),
      kMCPUpstreamHealthReady => (c.primary, c.primarySoft),
      kMCPUpstreamHealthOffline => (c.confirm, c.confirmSoft),
      kMCPUpstreamHealthUnprobed => (c.working, c.workingSoft),
      _ => (c.textTertiary, c.surfaceSubtle),
    };
    return McpTagPill(label: mcpHealthLabel(health), color: fg, background: bg);
  }
}

/// 调用结果状态徽章。
class McpCallStatusPill extends StatelessWidget {
  const McpCallStatusPill({super.key, required this.status});

  final String status;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final (Color fg, Color bg) = switch (status.trim().toLowerCase()) {
      kMCPCallStatusOK => (c.done, c.doneSoft),
      kMCPCallStatusToolError || kMCPCallStatusFailed => (
          c.confirm,
          c.confirmSoft,
        ),
      kMCPCallStatusBlocked => (c.working, c.workingSoft),
      _ => (c.textSecondary, c.surfaceSubtle),
    };
    return McpTagPill(
      label: mcpCallStatusLabel(status),
      color: fg,
      background: bg,
    );
  }
}

/// 前缀缓存待生效提示条：当设备存在已冻结工具列表的活跃会话时提示手动推送。
class McpPendingSyncBanner extends StatelessWidget {
  const McpPendingSyncBanner({
    super.key,
    required this.pendingSessions,
    required this.machineLabel,
    required this.onFlush,
    this.busy = false,
  });

  final int pendingSessions;
  final String machineLabel;
  final VoidCallback onFlush;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    if (pendingSessions <= 0) return const SizedBox.shrink();
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      decoration: BoxDecoration(
        color: c.workingSoft,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(color: c.working.withValues(alpha: 0.24)),
      ),
      child: Row(
        children: [
          Icon(Icons.layers_outlined, size: 17, color: c.working),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '$machineLabel 有 $pendingSessions 个活跃会话待同步最新工具列表',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: c.working,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '为保护模型前缀缓存命中率，配置变更已暂存；手动同步后会立即下发 tools/list_changed。',
                  style: TextStyle(fontSize: 11.5, color: c.textSecondary),
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          FilledButton.tonal(
            onPressed: busy ? null : onFlush,
            style: FilledButton.styleFrom(
              backgroundColor: c.working.withValues(alpha: 0.16),
              foregroundColor: c.working,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              minimumSize: const Size(0, 34),
            ),
            child: const Text('手动同步生效', style: TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
  }
}

/// 多设备横向快速切换胶囊条（用于单机覆写、客户端接入等按设备操作页）。
class McpDeviceSelectorStrip extends StatelessWidget {
  const McpDeviceSelectorStrip({
    super.key,
    required this.machines,
    required this.selectedMachineId,
    required this.onSelect,
  });

  final List<MCPMachineOverviewItem> machines;
  final String? selectedMachineId;
  final ValueChanged<String> onSelect;

  @override
  Widget build(BuildContext context) {
    if (machines.isEmpty) return const SizedBox.shrink();
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (var i = 0; i < machines.length; i++) ...[
            if (i > 0) const SizedBox(width: 8),
            _DeviceChip(
              machine: machines[i],
              selected: machines[i].machineId == selectedMachineId,
              onTap: () => onSelect(machines[i].machineId),
            ),
          ],
        ],
      ),
    );
  }
}

class _DeviceChip extends StatelessWidget {
  const _DeviceChip({
    required this.machine,
    required this.selected,
    required this.onTap,
  });

  final MCPMachineOverviewItem machine;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Material(
      color: selected ? c.textPrimary : c.card,
      borderRadius: BorderRadius.circular(QingyaRadius.pill),
      child: InkWell(
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(QingyaRadius.pill),
            border: Border.all(
              color: selected ? Colors.transparent : c.hairline,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: machine.online
                      ? (machine.summary.isRunning ? c.done : c.working)
                      : c.offline,
                ),
              ),
              const SizedBox(width: 7),
              Text(
                machine.machineName,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: selected ? c.card : c.textPrimary,
                ),
              ),
              if (machine.summary.pendingSyncSessions > 0) ...[
                const SizedBox(width: 6),
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: c.working,
                    shape: BoxShape.circle,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 键值对文本行编辑器（每行 `KEY=VALUE`，支持 `${secret:NAME}` 占位符提示）。
Map<String, String> parseKeyValueLines(String raw) {
  final out = <String, String>{};
  for (final line in raw.split('\n')) {
    final trimmed = line.trim();
    if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
    final idx = trimmed.indexOf('=');
    if (idx <= 0) continue;
    final k = trimmed.substring(0, idx).trim();
    final v = trimmed.substring(idx + 1).trim();
    if (k.isNotEmpty) out[k] = v;
  }
  return out;
}

String formatKeyValueLines(Map<String, String> map) {
  if (map.isEmpty) return '';
  final keys = map.keys.toList()..sort();
  return [for (final k in keys) '$k=${map[k] ?? ''}'].join('\n');
}

/// 复制文本到剪贴板并给出轻提示。
void copyMcpText(BuildContext context, String label, String value) {
  Clipboard.setData(ClipboardData(text: value));
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text('已复制$label')),
  );
}
