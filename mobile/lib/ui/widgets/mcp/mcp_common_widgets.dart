import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../domain/mcp_models.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import '../common/glass_surface.dart';

/// 桌面与移动端能力边界判定：
/// - 桌面宽屏（>= 720）：开放全部 Phase 1 + Phase 2 配置编辑、密钥/令牌管理与客户端接入能力
/// - 手机窄屏（< 720）：收口为状态查看、启停开关、配置同步、托管服务休眠/唤醒、脱敏调用明细与重放
bool isMcpDesktopEditMode(BuildContext context) {
  return isWideLayout(context);
}

/// 将 MCP 客户端标识映射为轻芽官方代理图标 slug（便于直接复用 `AgentIcon`）。
String mcpClientAgentSlug(String clientKind, {String fallbackName = ''}) {
  final raw = (clientKind.trim().isNotEmpty ? clientKind : fallbackName)
      .trim()
      .toLowerCase();
  if (raw.isEmpty) return 'unknown';
  switch (raw) {
    case 'claude-code':
    case 'claude code':
    case 'claude':
      return 'claude';
    case 'gemini-cli':
    case 'gemini cli':
    case 'gemini':
      return 'gemini';
    case 'kiro-cli':
    case 'kiro cli':
    case 'kiro':
      return 'kiro';
    case 'kimi-cli':
    case 'kimi cli':
    case 'kimi':
      return 'kimi';
    case 'vscode':
    case 'vs code':
      return 'vscode';
    default:
      if (raw.contains('claude')) return 'claude';
      if (raw.contains('codex')) return 'codex';
      if (raw.contains('antigravity')) return 'antigravity';
      if (raw.contains('opencode')) return 'opencode';
      if (raw.contains('gemini')) return 'gemini';
      if (raw.contains('kiro')) return 'kiro';
      if (raw.contains('kimi')) return 'kimi';
      if (raw.contains('copilot')) return 'copilot';
      if (raw.contains('cursor')) return 'cursor';
      if (raw.contains('windsurf')) return 'windsurf';
      if (raw == 'pi' || raw.startsWith('pi-') || raw.startsWith('pi_')) {
        return 'pi';
      }
      return raw;
  }
}

/// 解析类似 `#159A6E` 的十六进制颜色字符串。
Color? parseMcpHexColor(String raw) {
  final s = raw.trim().replaceFirst('#', '');
  if (s.length == 6) {
    final v = int.tryParse('FF$s', radix: 16);
    if (v != null) return Color(v);
  } else if (s.length == 8) {
    final v = int.tryParse(s, radix: 16);
    if (v != null) return Color(v);
  }
  return null;
}

/// 根据服务标识、名称和传输方式返回统一的语义图标（路由拓扑、服务表与详情抽屉共用）。
IconData mcpServiceSemanticIcon(
  String upstreamId,
  String title,
  String transport,
) {
  final key = '$upstreamId $title'.toLowerCase();
  if (key.contains('github') || key.contains('git')) {
    return Icons.account_tree_outlined;
  }
  if (key.contains('fs') ||
      key.contains('file') ||
      key.contains('文件') ||
      key.contains('目录')) {
    return Icons.folder_outlined;
  }
  if (key.contains('sql') ||
      key.contains('postgres') ||
      key.contains('mysql') ||
      key.contains('redis') ||
      key.contains('db')) {
    return Icons.storage_rounded;
  }
  if (key.contains('rag') ||
      key.contains('context') ||
      key.contains('doc') ||
      key.contains('知识') ||
      key.contains('文档')) {
    return Icons.menu_book_outlined;
  }
  if (key.contains('fetch') ||
      key.contains('web') ||
      key.contains('browser') ||
      key.contains('playwright')) {
    return Icons.language_rounded;
  }
  if (normalizeMcpTransport(transport) == kMCPTransportStdio) {
    return Icons.terminal_rounded;
  }
  return Icons.language_rounded;
}

/// 轻芽统一风格的二次确认弹窗（用于删除服务/项目/密钥/令牌、清空日志等不可逆操作）。
Future<bool> showMcpConfirmDialog(
  BuildContext context, {
  required String title,
  required String message,
  String confirmLabel = '确认删除',
  bool danger = true,
}) async {
  final res = await showQingyaAdaptiveSheet<bool>(
    context: context,
    desktopMaxWidth: 420,
    builder: (ctx) {
      final c = ctx.qingya;
      return Material(
        type: MaterialType.transparency,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 30,
                    height: 30,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: danger ? c.confirmSoft : c.workingSoft,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Icon(
                      danger
                          ? Icons.delete_outline_rounded
                          : Icons.warning_amber_rounded,
                      size: 17,
                      color: danger ? c.confirm : c.working,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      title,
                      style: TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w700,
                        color: c.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                message,
                style: TextStyle(
                  fontSize: 13,
                  height: 1.5,
                  color: c.textSecondary,
                ),
              ),
              const SizedBox(height: 18),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  McpSoftActionButton(
                    label: '取消',
                    compact: true,
                    onTap: () => Navigator.of(ctx).pop(false),
                  ),
                  const SizedBox(width: 8),
                  McpSoftActionButton(
                    label: confirmLabel,
                    danger: danger,
                    primary: !danger,
                    compact: true,
                    onTap: () => Navigator.of(ctx).pop(true),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    },
  );
  return res == true;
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
    ref.read(mcpGatewayTabProvider.notifier).state =
        tabIndex.clamp(kMcpTabRouting, kMcpTabCalls);
  }
  final router = GoRouter.maybeOf(context);
  if (router == null) return;
  final wide = isWideLayout(context);
  final q = (machineId != null && machineId.trim().isNotEmpty)
      ? '?machine=${Uri.encodeQueryComponent(machineId.trim())}'
      : '';
  if (wide) {
    router.go('/gateway$q');
  } else {
    router.push('/mobile-gateway$q');
  }
}

/// 本地单机 / 联机服务端热切换后，如检测到已有客户端接入原模式 MCP 网关，提示用户前往网关页重写配置。
Future<bool> showGatewayModeSwitchReminderDialog(
  BuildContext context, {
  required List<MCPClientSetupStatus> clients,
  required ConnectionMode targetMode,
}) async {
  final names = clients
      .map(
        (c) => c.displayName.trim().isNotEmpty
            ? c.displayName.trim()
            : c.client.trim(),
      )
      .where((e) => e.isNotEmpty)
      .toSet()
      .join('、');
  final targetLabel = targetMode == ConnectionMode.local ? '本地单机' : '联机服务端';
  final res = await showDialog<bool>(
    context: context,
    builder: (ctx) {
      final c = ctx.qingya;
      return AlertDialog(
        title: Row(
          children: [
            Icon(Icons.hub_outlined, size: 20, color: c.working),
            const SizedBox(width: 8),
            const Expanded(child: Text('建议重写 MCP 网关配置')),
          ],
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Text(
            '已切换为$targetLabel模式。检测到本机有 ${clients.length} 个客户端已接入原模式的 MCP 网关'
            '${names.isNotEmpty ? '（$names）' : ''}。\n\n'
            '本地单机与联机服务端使用相互独立的网关配置和入口令牌，建议前往 MCP 网关页重新写入客户端配置，避免代理调用鉴权失效。',
            style: TextStyle(
              fontSize: 13.5,
              height: 1.55,
              color: c.textSecondary,
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('稍后处理'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('前往网关页重写配置'),
          ),
        ],
      );
    },
  );
  return res == true;
}

/// 双端统一的 MCP 详情容器（完全对齐设备详情 / 会话详情 / 调用记录详情）：
/// - 桌面宽屏（>=720）：从右侧滑出通透详情抽屉，支持同抽屉内面包屑叠层下钻
/// - 手机窄屏（<720）：圆角实底底部抽屉
Future<T?> showMcpDetailPanel<T>(
  BuildContext context, {
  required String title,
  required Widget child,
  double drawerWidth = 660,
  double mobileHeightFactor = 0.90,
}) {
  if (isWideLayout(context)) {
    return showQingyaDetailDrawer<T>(
      context,
      title: title,
      width: drawerWidth,
      child: child,
    );
  }
  return showQingyaAdaptiveSheet<T>(
    context: context,
    mobileHeightFactor: mobileHeightFactor,
    expandMobileHeight: true,
    builder: (_) => child,
  );
}

/// 网关宽屏数据表容器（1:1 对齐设备管理页与调用记录页的数据表结构）：
/// 12px 卡片圆角 + 40px 浅灰表头栏 + 细底线 + 深色模式顶部 1px 高光线。
class McpDataTableCard extends StatelessWidget {
  const McpDataTableCard({
    super.key,
    required this.header,
    required this.rows,
    this.footer,
  });

  final Widget header;
  final List<Widget> rows;
  final Widget? footer;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          height: 40,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          decoration: BoxDecoration(
            color: c.surfaceSubtle.withValues(alpha: 0.55),
            border: Border(bottom: BorderSide(color: c.divider)),
          ),
          child: header,
        ),
        for (var i = 0; i < rows.length; i++) ...[
          if (i > 0) Divider(height: 1, color: c.divider),
          rows[i],
        ],
        if (footer != null) ...[
          Divider(height: 1, color: c.divider),
          footer!,
        ],
      ],
    );

    return Container(
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(color: c.hairline),
        boxShadow: c.cardShadow,
      ),
      clipBehavior: Clip.antiAlias,
      child: c.isDark
          ? Stack(
              children: [
                body,
                Positioned(
                  left: 0,
                  right: 0,
                  top: 0,
                  child: IgnorePointer(
                    child: Container(height: 1, color: c.topHighlight),
                  ),
                ),
              ],
            )
          : body,
    );
  }
}

/// 网关数据表表头文字单元格（对齐调用记录页 `_TableHeadCell`）。
class McpTableHeadCell extends StatelessWidget {
  const McpTableHeadCell({
    super.key,
    required this.label,
    this.alignEnd = false,
  });

  final String label;
  final bool alignEnd;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Align(
      alignment: alignEnd ? Alignment.centerRight : Alignment.centerLeft,
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w500,
          color: c.textTertiary,
        ),
      ),
    );
  }
}

/// 网关轻量错误横幅（对齐订阅额度页与设备页告警横幅）。
class McpInlineErrorBanner extends StatelessWidget {
  const McpInlineErrorBanner({
    super.key,
    required this.message,
  });

  final String message;

  @override
  Widget build(BuildContext context) {
    if (message.trim().isEmpty) return const SizedBox.shrink();
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: c.confirmSoft,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
      ),
      child: Row(
        children: [
          Icon(Icons.error_outline_rounded, size: 16, color: c.confirm),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: c.confirm,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 手机端复杂编辑区域的克制中性提示条（避免满屏蓝色厚框抢占视觉重心）。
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
        vertical: compact ? 9 : 11,
      ),
      decoration: BoxDecoration(
        color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.65 : 0.85),
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(color: c.hairline, width: 0.85),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              Icons.laptop_mac_rounded,
              size: compact ? 15 : 16,
              color: c.textSecondary,
            ),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: compact ? 12 : 12.5,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
                if (subtitle.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: 11.5,
                      height: 1.4,
                      color: c.textTertiary,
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

/// 待更新提示条：对齐设备页可更新横幅样式（柔和暖黄底色 + 图标 + 轻量右侧文字按钮）。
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
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: c.workingSoft,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
      ),
      child: Row(
        children: [
          Icon(Icons.sync_rounded, size: 16, color: c.working),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              '配置已更新，当前有 $pendingSessions 个进行中的对话沿用旧工具列表（新对话会自动生效）',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: c.working,
              ),
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: busy ? null : onFlush,
            style: TextButton.styleFrom(
              foregroundColor: c.working,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              minimumSize: const Size(0, 32),
            ),
            child: const Text(
              '立即更新对话',
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}

/// 轻芽全站统一风格的柔和按钮（8px 同心圆角、极细边框、轻按压缩放），
/// 用于卡片与抽屉内操作，与 FilterPill / QingyaHeaderActionPill 视觉同族。
class McpSoftActionButton extends StatelessWidget {
  const McpSoftActionButton({
    super.key,
    required this.label,
    required this.onTap,
    this.icon,
    this.primary = false,
    this.danger = false,
    this.loading = false,
    this.compact = false,
  });

  final String label;
  final VoidCallback? onTap;
  final IconData? icon;
  final bool primary;
  final bool danger;
  final bool loading;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final disabled = onTap == null || loading;
    final Color bg;
    final Color fg;
    final Color border;
    if (primary) {
      bg = c.textPrimary;
      fg = c.card;
      border = Colors.transparent;
    } else if (danger) {
      bg = c.confirmSoft;
      fg = c.confirm;
      border = c.confirm.withValues(alpha: 0.24);
    } else {
      bg = c.isDark
          ? c.surfaceSubtle.withValues(alpha: 0.65)
          : c.surfaceSubtle.withValues(alpha: 0.85);
      fg = c.textPrimary;
      border = c.hairline;
    }

    return QingyaTapScale(
      onTap: disabled ? null : onTap,
      pressedScale: 0.97,
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 140),
        opacity: disabled ? 0.45 : 1.0,
        child: Material(
          color: bg,
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          child: InkWell(
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
            onTap: disabled ? null : onTap,
            child: Container(
              height: compact ? 30 : 34,
              padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 12),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
                border: Border.all(color: border, width: 0.85),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (loading) ...[
                    SizedBox(
                      width: 13,
                      height: 13,
                      child:
                          CircularProgressIndicator(strokeWidth: 1.8, color: fg),
                    ),
                    const SizedBox(width: 6),
                  ] else if (icon != null) ...[
                    Icon(icon, size: compact ? 14 : 15, color: fg),
                    const SizedBox(width: 5),
                  ],
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: compact ? 12 : 12.5,
                      fontWeight: FontWeight.w600,
                      color: fg,
                      height: 1.1,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 极简状态圆点（取代满屏厚重胶囊标签）。
class McpStatusDot extends StatelessWidget {
  const McpStatusDot({
    super.key,
    required this.color,
    this.size = 8,
  });

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    );
  }
}

/// 顶栏右侧统一设备切换器（全网关 5 大子页共用，呈现当前设备运行状态与监听端口）。
class McpHeaderDeviceMenu extends StatelessWidget {
  const McpHeaderDeviceMenu({
    super.key,
    required this.machines,
    required this.selectedMachine,
    required this.onSelect,
    this.compact = false,
  });

  final List<MCPMachineOverviewItem> machines;
  final MCPMachineOverviewItem selectedMachine;
  final ValueChanged<String> onSelect;
  final bool compact;

  String _extractPort(String listenAddr) {
    final trimmed = listenAddr.trim();
    if (trimmed.isEmpty) return '';
    final idx = trimmed.lastIndexOf(':');
    if (idx < 0 || idx >= trimmed.length - 1) return '';
    return trimmed.substring(idx);
  }

  Color _dotColor(QingyaPalette c, MCPMachineOverviewItem m) {
    if (!m.online) return c.offline;
    if (m.summary.isRunning) return c.done;
    if (m.summary.hasPortConflict) return c.confirm;
    return c.working;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final portText = _extractPort(selectedMachine.summary.listenAddr);
    final showPort = !compact && portText.isNotEmpty;

    return PopupMenuButton<String>(
      tooltip: '切换设备',
      initialValue: selectedMachine.machineId,
      onSelected: onSelect,
      position: PopupMenuPosition.under,
      itemBuilder: (ctx) => [
        for (final m in machines)
          PopupMenuItem<String>(
            value: m.machineId,
            child: Row(
              children: [
                McpStatusDot(color: _dotColor(c, m), size: 7),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        m.machineName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: m.machineId == selectedMachine.machineId
                              ? FontWeight.w600
                              : FontWeight.w500,
                        ),
                      ),
                      Text(
                        m.online
                            ? [
                                mcpGatewayStateLabel(m.summary.state),
                                if (m.summary.listenAddr.trim().isNotEmpty)
                                  m.summary.listenAddr.trim(),
                              ].join(' · ')
                            : '离线',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11, color: c.textTertiary),
                      ),
                    ],
                  ),
                ),
                if (m.machineId == selectedMachine.machineId) ...[
                  const SizedBox(width: 8),
                  Icon(Icons.check_rounded, size: 16, color: c.primary),
                ],
              ],
            ),
          ),
      ],
      child: Container(
        height: compact ? 34 : 34,
        padding: EdgeInsets.symmetric(horizontal: compact ? 8 : 12),
        decoration: BoxDecoration(
          color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.78 : 0.88),
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
          border: Border.all(
            color: c.hairline.withValues(alpha: 0.9),
            width: 0.9,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            McpStatusDot(
              color: _dotColor(c, selectedMachine),
              size: compact ? 6.5 : 7,
            ),
            SizedBox(width: compact ? 5 : 7),
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: compact ? 84 : 148),
              child: Text(
                selectedMachine.machineName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: compact ? 11.5 : 12.5,
                  fontWeight: FontWeight.w600,
                  color: c.textPrimary,
                  height: 1.1,
                ),
              ),
            ),
            if (showPort) ...[
              const SizedBox(width: 4),
              Text(
                portText,
                style: qingyaMonoStyle(
                  size: 11.5,
                  color: c.textTertiary,
                ),
              ),
            ],
            SizedBox(width: compact ? 2 : 3),
            Icon(
              Icons.keyboard_arrow_down_rounded,
              size: compact ? 14 : 16,
              color: c.textTertiary,
            ),
          ],
        ),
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
