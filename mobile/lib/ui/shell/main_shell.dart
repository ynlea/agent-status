import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/desktop/desktop_monitor.dart';
import '../../data/desktop/desktop_platform.dart';
import '../../data/repo/release_provider.dart';
import '../../data/repo/status_repository.dart';
import '../../domain/models.dart';
import '../../theme/qingya_theme.dart';
import '../widgets/common/brand_mark.dart';
import '../widgets/common/command_palette.dart';
import 'responsive_layout.dart';

class _NavDestination {
  const _NavDestination({
    required this.label,
    this.shortLabel,
    required this.icon,
    required this.activeIcon,
  });

  final String label;
  final String? shortLabel;
  final IconData icon;
  final IconData activeIcon;

  String get compactLabel => shortLabel ?? label;
}

const _destinations = <_NavDestination>[
  _NavDestination(
    label: '总览',
    icon: Icons.grid_view_outlined,
    activeIcon: Icons.grid_view_rounded,
  ),
  _NavDestination(
    label: '会话',
    icon: Icons.chat_bubble_outline_rounded,
    activeIcon: Icons.chat_bubble_rounded,
  ),
  _NavDestination(
    label: '设备',
    icon: Icons.dns_outlined,
    activeIcon: Icons.dns_rounded,
  ),
  _NavDestination(
    label: '用量',
    icon: Icons.bar_chart_outlined,
    activeIcon: Icons.bar_chart_rounded,
  ),
  _NavDestination(
    label: '调用记录',
    shortLabel: '记录',
    icon: Icons.receipt_long_outlined,
    activeIcon: Icons.receipt_long_rounded,
  ),
  _NavDestination(
    label: '设置',
    icon: Icons.tune_outlined,
    activeIcon: Icons.tune_rounded,
  ),
];

class _OpenPaletteIntent extends Intent {
  const _OpenPaletteIntent();
}

/// 双端统一自适应主壳层：
/// - 宽屏（>=720）：冷灰极客可折叠侧栏（含 Ctrl+K 快捷搜索框 + 底部服务/本机采集双状态胶囊）
/// - 窄屏（<720）：底部 5 栏矢量导航
class MainShell extends ConsumerStatefulWidget {
  const MainShell({super.key, required this.navigationShell});

  final StatefulNavigationShell navigationShell;

  @override
  ConsumerState<MainShell> createState() => _MainShellState();
}

class _MainShellState extends ConsumerState<MainShell>
    with WidgetsBindingObserver {
  bool _sidebarCollapsed = false;
  DesktopMonitorState _desktopMonitor = DesktopMonitorController.instance.state;
  StreamSubscription<DesktopMonitorState>? _desktopMonSub;

  void _onTap(int index) {
    widget.navigationShell.goBranch(
      index,
      initialLocation: index == widget.navigationShell.currentIndex,
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _desktopMonSub =
        DesktopMonitorController.instance.stateStream.listen((next) {
      if (mounted) setState(() => _desktopMonitor = next);
    });
  }

  @override
  void dispose() {
    unawaited(_desktopMonSub?.cancel() ?? Future.value());
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(ref.read(statusRepositoryProvider.notifier).softRefresh());
    }
  }

  void _openCommandPalette() {
    unawaited(showQingyaCommandPalette(context, ref));
  }

  void _showDesktopMonitorSheet() {
    final c = context.qingya;
    final st = _desktopMonitor;
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('本机内置监测端'),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: st.running ? c.online : c.offline,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        st.statusLabel,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
                if (st.binaryPath.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(
                    '二进制路径',
                    style: TextStyle(fontSize: 11, color: c.textTertiary),
                  ),
                  const SizedBox(height: 2),
                  SelectableText(
                    st.binaryPath,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontFamily: 'monospace',
                      color: c.textSecondary,
                    ),
                  ),
                ],
                if (st.configPath.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    '托管配置文件',
                    style: TextStyle(fontSize: 11, color: c.textTertiary),
                  ),
                  const SizedBox(height: 2),
                  SelectableText(
                    st.configPath,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontFamily: 'monospace',
                      color: c.textSecondary,
                    ),
                  ),
                ],
                if ((st.lastError ?? '').isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: c.confirmSoft,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      st.lastError!,
                      style: TextStyle(fontSize: 12, color: c.confirm),
                    ),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.of(ctx).pop();
                context.go('/settings');
              },
              child: const Text('前往设置'),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              style: TextButton.styleFrom(foregroundColor: c.textSecondary),
              child: const Text('关闭'),
            ),
            FilledButton.icon(
              onPressed: () {
                Navigator.of(ctx).pop();
                unawaited(DesktopMonitorController.instance.restart());
              },
              icon: const Icon(Icons.restart_alt_rounded, size: 15),
              label: const Text('立即重启'),
              style: FilledButton.styleFrom(
                minimumSize: const Size(0, 36),
                padding: const EdgeInsets.symmetric(horizontal: 14),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final viewport = viewportOf(context);
    final index = widget.navigationShell.currentIndex;
    final snapshot = ref.watch(statusRepositoryProvider);
    final latestRel = ref.watch(latestReleaseProvider).valueOrNull;

    final confirmCount = snapshot.activeSessions
        .where((s) => s.state == SessionState.confirm)
        .length;
    final activeCount = snapshot.activeSessions.length;
    final outdatedDevicesCount = latestRel == null
        ? 0
        : snapshot.machines
            .where(
              (m) =>
                  m.online &&
                  isMonitorVersionOutdated(m.version, latestRel.tag),
            )
            .length;

    Widget shellBody;
    if (viewport != QingyaViewport.compact) {
      final collapsed =
          viewport == QingyaViewport.medium ? true : _sidebarCollapsed;
      shellBody = Scaffold(
        backgroundColor: c.scaffold,
        body: Row(
          children: [
            _CollapsibleSidebar(
              index: index,
              collapsed: collapsed,
              canToggle: viewport == QingyaViewport.expanded,
              connected: snapshot.connected,
              confirmCount: confirmCount,
              activeCount: activeCount,
              outdatedDevicesCount: outdatedDevicesCount,
              desktopMonitor: _desktopMonitor,
              onToggle: () =>
                  setState(() => _sidebarCollapsed = !_sidebarCollapsed),
              onTap: _onTap,
              onOpenCommandPalette: _openCommandPalette,
              onRefreshServer: () =>
                  unawaited(ref.read(statusRepositoryProvider.notifier).refresh()),
              onTapDesktopMonitor: _showDesktopMonitorSheet,
            ),
            Expanded(
              child: ColoredBox(
                color: c.scaffold,
                child: widget.navigationShell,
              ),
            ),
          ],
        ),
      );
    } else {
      shellBody = Scaffold(
        backgroundColor: c.scaffold,
        body: widget.navigationShell,
        bottomNavigationBar: Container(
          decoration: BoxDecoration(
            color: c.card,
            border: Border(top: BorderSide(color: c.border)),
          ),
          child: SafeArea(
            top: false,
            child: SizedBox(
              height: 58,
              child: Row(
                children: [
                  for (var i = 0; i < _destinations.length; i++)
                    _MobileNavItem(
                      destination: _destinations[i],
                      selected: index == i,
                      badgeCount: i == 1
                          ? confirmCount
                          : (i == 2 ? outdatedDevicesCount : 0),
                      badgeWarning: i == 2 && outdatedDevicesCount > 0,
                      onTap: () => _onTap(i),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    // 全局挂载 Ctrl+K / ⌘K 快捷命令面板
    return Shortcuts(
      shortcuts: const <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.keyK, control: true):
            _OpenPaletteIntent(),
        SingleActivator(LogicalKeyboardKey.keyK, meta: true):
            _OpenPaletteIntent(),
      },
      child: Actions(
        actions: <Type, Action<Intent>>{
          _OpenPaletteIntent: CallbackAction<_OpenPaletteIntent>(
            onInvoke: (_) {
              _openCommandPalette();
              return null;
            },
          ),
        },
        child: Focus(
          autofocus: false,
          child: shellBody,
        ),
      ),
    );
  }
}

class _CollapsibleSidebar extends StatelessWidget {
  const _CollapsibleSidebar({
    required this.index,
    required this.collapsed,
    required this.canToggle,
    required this.connected,
    required this.confirmCount,
    required this.activeCount,
    required this.outdatedDevicesCount,
    required this.desktopMonitor,
    required this.onToggle,
    required this.onTap,
    required this.onOpenCommandPalette,
    required this.onRefreshServer,
    required this.onTapDesktopMonitor,
  });

  final int index;
  final bool collapsed;
  final bool canToggle;
  final bool connected;
  final int confirmCount;
  final int activeCount;
  final int outdatedDevicesCount;
  final DesktopMonitorState desktopMonitor;
  final VoidCallback onToggle;
  final ValueChanged<int> onTap;
  final VoidCallback onOpenCommandPalette;
  final VoidCallback onRefreshServer;
  final VoidCallback onTapDesktopMonitor;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final width = collapsed ? 64.0 : 216.0;

    return AnimatedContainer(
      duration: const Duration(milliseconds: 160),
      curve: Curves.easeOutCubic,
      width: width,
      decoration: BoxDecoration(
        color: c.card,
        border: Border(right: BorderSide(color: c.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 品牌标识与折叠按钮
          Padding(
            padding: EdgeInsets.fromLTRB(
              collapsed ? 14 : 14,
              14,
              collapsed ? 14 : 8,
              10,
            ),
            child: Row(
              mainAxisAlignment: collapsed
                  ? MainAxisAlignment.center
                  : MainAxisAlignment.start,
              children: [
                const QingyaBrandMark(size: 28),
                if (!collapsed) ...[
                  const SizedBox(width: 9),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '轻芽',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w800,
                            color: c.textPrimary,
                            height: 1.1,
                            letterSpacing: -0.2,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'AGENT CONSOLE',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 9.5,
                            fontFamily: 'monospace',
                            fontWeight: FontWeight.w600,
                            color: c.textTertiary,
                            letterSpacing: 0.6,
                            height: 1.1,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (canToggle)
                    IconButton(
                      tooltip: '收起侧栏',
                      onPressed: onToggle,
                      visualDensity: VisualDensity.compact,
                      constraints:
                          const BoxConstraints(minWidth: 28, minHeight: 28),
                      padding: EdgeInsets.zero,
                      icon: Icon(
                        Icons.keyboard_double_arrow_left_rounded,
                        size: 16,
                        color: c.textTertiary,
                      ),
                    ),
                ],
              ],
            ),
          ),
          // 全局搜索触发条（Ctrl+K）
          Padding(
            padding: EdgeInsets.fromLTRB(
              collapsed ? 10 : 10,
              0,
              collapsed ? 10 : 10,
              10,
            ),
            child: Tooltip(
              message: '全局快捷搜索 (Ctrl+K)',
              child: Material(
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(8),
                child: InkWell(
                  borderRadius: BorderRadius.circular(8),
                  hoverColor: c.surfaceHover,
                  onTap: onOpenCommandPalette,
                  child: Container(
                    height: 32,
                    padding: EdgeInsets.symmetric(
                      horizontal: collapsed ? 0 : 9,
                    ),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: c.border),
                    ),
                    child: Row(
                      mainAxisAlignment: collapsed
                          ? MainAxisAlignment.center
                          : MainAxisAlignment.start,
                      children: [
                        Icon(
                          Icons.search_rounded,
                          size: 15,
                          color: c.textTertiary,
                        ),
                        if (!collapsed) ...[
                          const SizedBox(width: 7),
                          Expanded(
                            child: Text(
                              '快速搜索…',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: c.textTertiary,
                              ),
                            ),
                          ),
                          const KbdChip(label: 'Ctrl K'),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          Divider(height: 1, color: c.divider),
          const SizedBox(height: 8),
          // 导航项
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Column(
              children: [
                for (var i = 0; i < _destinations.length; i++)
                  _SidebarTile(
                    destination: _destinations[i],
                    selected: index == i,
                    collapsed: collapsed,
                    badgeCount: i == 1
                        ? (confirmCount > 0 ? confirmCount : activeCount)
                        : (i == 2 ? outdatedDevicesCount : 0),
                    badgeColor: i == 1 && confirmCount > 0
                        ? c.confirm
                        : (i == 2 && outdatedDevicesCount > 0
                            ? c.working
                            : null),
                    badgeSoft: i == 1 && confirmCount > 0
                        ? c.confirmSoft
                        : (i == 2 && outdatedDevicesCount > 0
                            ? c.workingSoft
                            : null),
                    onTap: () => onTap(i),
                  ),
              ],
            ),
          ),
          const Spacer(),
          if (collapsed && canToggle)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Center(
                child: IconButton(
                  tooltip: '展开侧栏',
                  onPressed: onToggle,
                  visualDensity: VisualDensity.compact,
                  icon: Icon(
                    Icons.keyboard_double_arrow_right_rounded,
                    size: 16,
                    color: c.textTertiary,
                  ),
                ),
              ),
            ),
          Divider(height: 1, color: c.divider),
          // 底部双状态胶囊：服务端连接 + 本机内置监测端
          Padding(
            padding: EdgeInsets.fromLTRB(
              collapsed ? 8 : 10,
              10,
              collapsed ? 8 : 10,
              12,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _SidebarStatusPill(
                  collapsed: collapsed,
                  dotColor: connected ? c.online : c.offline,
                  label: connected ? '服务端已连接' : '服务端未连接',
                  tooltip: connected ? '点击立即刷新服务端状态' : '服务端连接已断开，点击重试',
                  onTap: onRefreshServer,
                ),
                if (isDesktopMonitorSupported) ...[
                  const SizedBox(height: 6),
                  _SidebarStatusPill(
                    collapsed: collapsed,
                    dotColor: desktopMonitor.running
                        ? c.online
                        : ((desktopMonitor.lastError ?? '').isNotEmpty
                            ? c.confirm
                            : c.offline),
                    label: desktopMonitor.running
                        ? '本机采集运行中'
                        : desktopMonitor.statusLabel,
                    tooltip: '本机内置监测端：${desktopMonitor.statusLabel}（点击查看或重启）',
                    onTap: onTapDesktopMonitor,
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

class _SidebarStatusPill extends StatelessWidget {
  const _SidebarStatusPill({
    required this.collapsed,
    required this.dotColor,
    required this.label,
    required this.tooltip,
    required this.onTap,
  });

  final bool collapsed;
  final Color dotColor;
  final String label;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: c.surfaceSubtle,
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          hoverColor: c.surfaceHover,
          onTap: onTap,
          child: Container(
            padding: EdgeInsets.symmetric(
              horizontal: collapsed ? 0 : 9,
              vertical: 7,
            ),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: c.border),
            ),
            child: Row(
              mainAxisAlignment: collapsed
                  ? MainAxisAlignment.center
                  : MainAxisAlignment.start,
              children: [
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    color: dotColor,
                    shape: BoxShape.circle,
                  ),
                ),
                if (!collapsed) ...[
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                        color: c.textSecondary,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SidebarTile extends StatelessWidget {
  const _SidebarTile({
    required this.destination,
    required this.selected,
    required this.collapsed,
    required this.badgeCount,
    this.badgeColor,
    this.badgeSoft,
    required this.onTap,
  });

  final _NavDestination destination;
  final bool selected;
  final bool collapsed;
  final int badgeCount;
  final Color? badgeColor;
  final Color? badgeSoft;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final fg = selected ? c.textPrimary : c.textSecondary;

    final tile = Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Material(
        color: selected ? c.surfaceSubtle : Colors.transparent,
        borderRadius: BorderRadius.circular(6),
        child: InkWell(
          borderRadius: BorderRadius.circular(6),
          hoverColor: c.surfaceSubtle.withValues(alpha: 0.7),
          onTap: onTap,
          child: SizedBox(
            height: 34,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: collapsed ? 0 : 10),
              child: Row(
                mainAxisAlignment: collapsed
                    ? MainAxisAlignment.center
                    : MainAxisAlignment.start,
                children: [
                  Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Icon(
                        selected ? destination.activeIcon : destination.icon,
                        size: 18,
                        color: fg,
                      ),
                      if (collapsed && badgeColor != null && badgeCount > 0)
                        Positioned(
                          right: -3,
                          top: -3,
                          child: Container(
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              color: badgeColor,
                              shape: BoxShape.circle,
                            ),
                          ),
                        ),
                    ],
                  ),
                  if (!collapsed) ...[
                    const SizedBox(width: 9),
                    Expanded(
                      child: Text(
                        destination.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight:
                              selected ? FontWeight.w700 : FontWeight.w500,
                          color: selected ? c.textPrimary : c.textSecondary,
                        ),
                      ),
                    ),
                    if (badgeCount > 0)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 1.5,
                        ),
                        decoration: BoxDecoration(
                          color: badgeSoft ?? c.surfaceSubtle,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          '$badgeCount',
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            fontFeatures: kTabularFigures,
                            color: badgeColor ?? c.textSecondary,
                          ),
                        ),
                      ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );

    if (collapsed) {
      return Tooltip(message: destination.label, child: tile);
    }
    return tile;
  }
}

class _MobileNavItem extends StatelessWidget {
  const _MobileNavItem({
    required this.destination,
    required this.selected,
    required this.badgeCount,
    this.badgeWarning = false,
    required this.onTap,
  });

  final _NavDestination destination;
  final bool selected;
  final int badgeCount;
  final bool badgeWarning;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final color = selected ? c.primary : c.navInactive;
    final badgeBg = badgeWarning ? c.working : c.confirm;
    return Expanded(
      child: InkWell(
        onTap: onTap,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 140),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: selected ? c.primarySoft : Colors.transparent,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(
                    selected ? destination.activeIcon : destination.icon,
                    size: 19,
                    color: color,
                  ),
                ),
                if (badgeCount > 0)
                  Positioned(
                    right: 4,
                    top: 0,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: badgeBg,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        badgeCount > 9 ? '9+' : '$badgeCount',
                        style: const TextStyle(
                          fontSize: 9,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                          height: 1.1,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 2),
            Text(
              destination.compactLabel,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
