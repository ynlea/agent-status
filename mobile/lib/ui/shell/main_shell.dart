import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:motor/motor.dart';

import '../../data/desktop/desktop_monitor.dart';
import '../../data/desktop/desktop_platform.dart';
import '../../data/desktop/window_controller.dart';
import '../../data/prefs/active_connection.dart';
import '../../data/prefs/package_info_provider.dart';
import '../../data/prefs/settings_store.dart';
import '../../data/repo/mcp_repository.dart';
import '../../data/repo/quota_repository.dart';
import '../../data/repo/release_provider.dart';
import '../../data/repo/skill_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../data/repo/usage_events_repository.dart';
import '../../data/repo/usage_repository.dart';
import '../../data/update/app_update_controller.dart';
import '../../domain/models.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../pages/settings_page.dart';
import '../widgets/common/app_update_banner.dart';
import '../widgets/common/brand_mark.dart';
import '../widgets/common/changelog_sheet.dart';
import '../widgets/common/command_palette.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/liquid_nav_bar.dart';
import 'responsive_layout.dart';

class _NavDestination {
  const _NavDestination({
    required this.label,
    required this.icon,
    required this.activeIcon,
  });

  final String label;
  final IconData icon;
  final IconData activeIcon;
}

const _primaryDestinations = <_NavDestination>[
  _NavDestination(
    label: '总览',
    icon: Icons.grid_view_outlined,
    activeIcon: Icons.grid_view_rounded,
  ),
  _NavDestination(
    label: '会话',
    icon: Icons.bolt_outlined,
    activeIcon: Icons.bolt_rounded,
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
];

const _localMachineDestination = _NavDestination(
  label: '本机',
  icon: Icons.computer_outlined,
  activeIcon: Icons.computer_rounded,
);

const _secondaryDestinations = <_NavDestination>[
  _NavDestination(
    label: '订阅额度',
    icon: Icons.donut_large_outlined,
    activeIcon: Icons.donut_large_rounded,
  ),
  _NavDestination(
    label: '调用记录',
    icon: Icons.receipt_long_outlined,
    activeIcon: Icons.receipt_long_rounded,
  ),
  _NavDestination(
    label: '设置',
    icon: Icons.tune_outlined,
    activeIcon: Icons.tune_rounded,
  ),
];

enum _WorkspaceNavKind { branch, gateway, skill }

/// 工作区桌面侧栏分组（代理装配 / MCP 服务 / SKILL 库 / 项目覆写）。
const _workspaceDestinations = <(_NavDestination, _WorkspaceNavKind, int)>[
  (
    _NavDestination(
      label: '代理装配',
      icon: Icons.grid_view_outlined,
      activeIcon: Icons.grid_view_rounded,
    ),
    _WorkspaceNavKind.branch,
    9,
  ),
  (
    _NavDestination(
      label: 'MCP 服务',
      icon: Icons.extension_outlined,
      activeIcon: Icons.extension_rounded,
    ),
    _WorkspaceNavKind.gateway,
    kMcpTabServices,
  ),
  (
    _NavDestination(
      label: 'SKILL 库',
      icon: Icons.auto_awesome_outlined,
      activeIcon: Icons.auto_awesome_rounded,
    ),
    _WorkspaceNavKind.skill,
    kSkillTabLibrary,
  ),
  (
    _NavDestination(
      label: '项目覆写',
      icon: Icons.folder_outlined,
      activeIcon: Icons.folder_rounded,
    ),
    _WorkspaceNavKind.branch,
    10,
  ),
];

/// MCP 网关运行态桌面侧栏分组（实时路由 / 调用日志）。
const _gatewayDestinations = <(_NavDestination, int)>[
  (
    _NavDestination(
      label: '实时路由',
      icon: Icons.hub_outlined,
      activeIcon: Icons.hub_rounded,
    ),
    kMcpTabRouting,
  ),
  (
    _NavDestination(
      label: '调用日志',
      icon: Icons.swap_horiz_outlined,
      activeIcon: Icons.swap_horiz_rounded,
    ),
    kMcpTabCalls,
  ),
];

class _OpenPaletteIntent extends Intent {
  const _OpenPaletteIntent();
}

/// 双端统一自适应主壳层：
/// - 桌面宽屏（>=720）：通透轻盈可折叠侧栏（4 大主区 + 调用记录 + 底部设置与极简状态提示）
/// - 手机窄屏（<720）：4 项悬浮液态毛玻璃胶囊底栏，仅在主标签根路径显示，子页平滑收起
class MainShell extends ConsumerStatefulWidget {
  const MainShell({
    super.key,
    required this.navigationShell,
    required this.location,
  });

  final StatefulNavigationShell navigationShell;
  final String location;

  @override
  ConsumerState<MainShell> createState() => _MainShellState();
}

class _MainShellState extends ConsumerState<MainShell>
    with WidgetsBindingObserver {
  bool? _sidebarCollapsedOverride;
  TodayOverviewRepository? _overviewRepo;
  UsageRepository? _usageRepo;
  UsageEventsRepository? _recordsRepo;
  AppUpdateController? _updateCtrl;
  bool _wasSettingsTab = false;
  bool _desktopBackgrounded = false;
  StreamSubscription<DesktopWindowMode>? _desktopModeSub;

  void _syncTabVisibility() {
    if (!mounted) return;
    final visible = !_desktopBackgrounded;
    final idx = widget.navigationShell.currentIndex;
    final overviewVisible = visible && (idx == 0 || idx == 2);
    final usageVisible = visible && idx == 3;
    final recordsVisible = visible && idx == 5;
    final settingsVisible = visible && idx == 6;
    final gatewayVisible = visible && idx == 7;
    if (ref.read(mcpGatewayShellVisibleProvider) != gatewayVisible) {
      ref.read(mcpGatewayShellVisibleProvider.notifier).state = gatewayVisible;
    }
    if (overviewVisible || _overviewRepo != null) {
      _overviewRepo ??= ref.read(todayOverviewUsageProvider.notifier);
      _overviewRepo!.setPageVisible(overviewVisible);
    }
    if (usageVisible || _usageRepo != null) {
      _usageRepo ??= ref.read(usageRepositoryProvider.notifier);
      _usageRepo!.setPageVisible(usageVisible);
    }
    if (recordsVisible || _recordsRepo != null) {
      _recordsRepo ??= ref.read(usageEventsRepositoryProvider.notifier);
      _recordsRepo!.setPageVisible(recordsVisible);
    }
    if (settingsVisible != _wasSettingsTab) {
      _wasSettingsTab = settingsVisible;
      _updateCtrl ??= ref.read(appUpdateControllerProvider.notifier);
      _updateCtrl!.setSettingsPageVisible(settingsVisible);
    }
  }

  void _onTap(int index) {
    if (index == 6) {
      ref.read(settingsHubResetTickProvider.notifier).state++;
    }
    if (index == 9 || index == 10) {
      final mcpCur = ref.read(mcpGatewayRepositoryProvider);
      if (!mcpCur.initialized && !mcpCur.loading) {
        unawaited(
          ref.read(mcpGatewayRepositoryProvider.notifier).ensureInitialized(),
        );
      }
      final skillCur = ref.read(skillRepositoryProvider);
      if (!skillCur.initialized && !skillCur.loading) {
        unawaited(ref.read(skillRepositoryProvider.notifier).ensureInitialized());
      }
    }
    widget.navigationShell.goBranch(
      index,
      initialLocation: index == widget.navigationShell.currentIndex || index == 6,
    );
  }

  void _onSelectGatewayTab(int tab) {
    if (tab == kMcpTabClients) {
      _onTap(9);
      return;
    }
    if (tab == kMcpTabProjects) {
      _onTap(10);
      return;
    }
    final targetTab = tab.clamp(kMcpTabRouting, kMcpTabCalls);
    ref.read(mcpGatewayTabProvider.notifier).state = targetTab;
    if (widget.navigationShell.currentIndex != 7) {
      _onTap(7);
    }
    if (targetTab == kMcpTabCalls) {
      final cur = ref.read(mcpGatewayRepositoryProvider);
      final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
      if (cur.callsPage == null) {
        unawaited(repo.loadCalls());
      }
      if (cur.analytics == null) {
        unawaited(repo.loadAnalytics(silent: true));
      }
    }
  }

  void _onSelectSkillTab(int tab) {
    if (tab == kSkillTabAgents) {
      _onTap(9);
      return;
    }
    final targetTab = tab.clamp(kSkillTabLibrary, kSkillTabDiscover);
    ref.read(skillTabProvider.notifier).state = targetTab;
    if (widget.navigationShell.currentIndex != 8) {
      _onTap(8);
    }
    final cur = ref.read(skillRepositoryProvider);
    if (!cur.initialized && !cur.loading) {
      unawaited(ref.read(skillRepositoryProvider.notifier).ensureInitialized());
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (isQingyaDesktop) {
      _desktopBackgrounded = QingyaWindowController.instance.isBackground;
      _desktopModeSub = QingyaWindowController.instance.modeStream.listen(
        (mode) {
          final nextBg = mode != DesktopWindowMode.normal;
          if (_desktopBackgrounded == nextBg) return;
          _desktopBackgrounded = nextBg;
          _syncTabVisibility();
          if (!nextBg && mounted) {
            unawaited(ref.read(statusRepositoryProvider.notifier).softRefresh());
            unawaited(
              ref.read(quotaRepositoryProvider.notifier).refresh(silent: true),
            );
            _overviewRepo?.onAppResumed();
            _usageRepo?.onAppResumed();
            _recordsRepo?.onAppResumed();
          }
        },
      );
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncTabVisibility();
      _syncAutoUpdateCheck();
    });
  }

  void _syncAutoUpdateCheck([AppSettings? override]) {
    if (!mounted) return;
    final AppSettings settings = override ?? ref.read(settingsProvider);
    final ctrl = ref.read(appUpdateControllerProvider.notifier);
    _updateCtrl = ctrl;
    ctrl.syncIgnoredTag(settings.ignoredUpdateTag);
    ctrl.configureAutoCheck(
      enabled: settings.autoCheckUpdates && !settings.demoMode,
      contextLoader: () async {
        if (!mounted) return null;
        final cur = ref.read(settingsProvider);
        if (!cur.autoCheckUpdates || cur.demoMode) return null;
        final info = await ref.read(packageInfoProvider.future);
        if (!mounted) return null;
        final conn = ref.read(activeConnectionProvider);
        final useOnline = conn.isOnlineMode && conn.canRequestApi;
        return (
          currentVersion: info.version,
          serverBaseUrl: useOnline ? conn.baseUrl : null,
          apiKey: useOnline ? conn.apiKey : null,
        );
      },
    );
  }

  @override
  void didUpdateWidget(covariant MainShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.navigationShell.currentIndex !=
        widget.navigationShell.currentIndex) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _syncTabVisibility());
    }
  }

  @override
  void dispose() {
    unawaited(_desktopModeSub?.cancel() ?? Future.value());
    _overviewRepo?.setPageVisible(false);
    _usageRepo?.setPageVisible(false);
    _recordsRepo?.setPageVisible(false);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (!isQingyaDesktop) {
        ref.read(statusRepositoryProvider.notifier).setAppBackgrounded(false);
      }
      unawaited(ref.read(statusRepositoryProvider.notifier).softRefresh());
      unawaited(ref.read(quotaRepositoryProvider.notifier).refresh(silent: true));
      _overviewRepo?.onAppResumed();
      _usageRepo?.onAppResumed();
      _recordsRepo?.onAppResumed();
    } else if (!isQingyaDesktop &&
        (state == AppLifecycleState.paused ||
            state == AppLifecycleState.hidden ||
            state == AppLifecycleState.detached)) {
      ref.read(statusRepositoryProvider.notifier).setAppBackgrounded(true);
    }
  }

  void _openCommandPalette() {
    unawaited(showQingyaCommandPalette(context, ref));
  }

  bool get _isMobileRootTab {
    final loc = widget.location;
    return loc == '/home' ||
        loc == '/sessions' ||
        loc == '/devices' ||
        loc == '/usage';
  }

  void _showDesktopMonitorSheet() {
    final st = ref.read(desktopMonitorStateProvider);
    final conn = ref.read(activeConnectionProvider);
    final isLocalMode = conn.isLocalMode;
    unawaited(
      showQingyaAdaptiveSheet<void>(
        context: context,
        desktopMaxWidth: 440,
        builder: (ctx) {
          final c = ctx.qingya;
          return Padding(
            padding: const EdgeInsets.fromLTRB(22, 20, 22, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Container(
                      width: 9,
                      height: 9,
                      decoration: BoxDecoration(
                        color: st.running ? c.online : c.offline,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Text(
                        isLocalMode ? '本机服务' : '本机采集服务',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                    Text(
                      st.statusLabel,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        color: st.running ? c.online : c.textSecondary,
                      ),
                    ),
                  ],
                ),
                if ((st.lastError ?? '').isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: c.confirmSoft,
                      borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    ),
                    child: Text(
                      st.lastError!,
                      style: TextStyle(fontSize: 12.5, color: c.confirm),
                    ),
                  ),
                ],
                if (st.binaryPath.isNotEmpty ||
                    st.configPath.isNotEmpty ||
                    (isLocalMode && st.localDbPath.isNotEmpty)) ...[
                  const SizedBox(height: 14),
                  QingyaCollapsibleSection(
                    title: '诊断信息',
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (isLocalMode && st.localBaseUrl.isNotEmpty) ...[
                          Text(
                            '回环地址',
                            style: TextStyle(
                              fontSize: 11,
                              color: c.textTertiary,
                            ),
                          ),
                          const SizedBox(height: 3),
                          SelectableText(
                            st.localBaseUrl,
                            style: qingyaMonoStyle(
                              size: 11.5,
                              color: c.textSecondary,
                              tabular: false,
                            ),
                          ),
                          const SizedBox(height: 10),
                        ],
                        if (isLocalMode && st.localDbPath.isNotEmpty) ...[
                          Text(
                            '本地数据库',
                            style: TextStyle(
                              fontSize: 11,
                              color: c.textTertiary,
                            ),
                          ),
                          const SizedBox(height: 3),
                          SelectableText(
                            st.localDbPath,
                            style: qingyaMonoStyle(
                              size: 11.5,
                              color: c.textSecondary,
                              tabular: false,
                            ),
                          ),
                          const SizedBox(height: 10),
                        ],
                        if (st.binaryPath.isNotEmpty) ...[
                          Text(
                            '程序位置',
                            style: TextStyle(
                              fontSize: 11,
                              color: c.textTertiary,
                            ),
                          ),
                          const SizedBox(height: 3),
                          SelectableText(
                            st.binaryPath,
                            style: qingyaMonoStyle(
                              size: 11.5,
                              color: c.textSecondary,
                              tabular: false,
                            ),
                          ),
                        ],
                        if (st.configPath.isNotEmpty) ...[
                          const SizedBox(height: 10),
                          Text(
                            '配置位置',
                            style: TextStyle(
                              fontSize: 11,
                              color: c.textTertiary,
                            ),
                          ),
                          const SizedBox(height: 3),
                          SelectableText(
                            st.configPath,
                            style: qingyaMonoStyle(
                              size: 11.5,
                              color: c.textSecondary,
                              tabular: false,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 18),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        context.go('/settings');
                      },
                      child: const Text('前往设置'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        unawaited(DesktopMonitorController.instance.restart());
                      },
                      icon: const Icon(Icons.restart_alt_rounded, size: 16),
                      label: Text(isLocalMode ? '重启本机服务' : '重新启动'),
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final viewport = viewportOf(context);
    final index = widget.navigationShell.currentIndex;
    final activeConn = ref.watch(activeConnectionProvider);
    final desktopMonitor = ref.watch(desktopMonitorStateProvider);
    final isLocalMode = activeConn.isLocalMode;
    final latestRel =
        isLocalMode ? null : ref.watch(latestReleaseProvider).valueOrNull;
    final shellStats = ref.watch(
      statusRepositoryProvider.select((snap) {
        var confirm = 0;
        var active = 0;
        for (final s in snap.sessions) {
          if (!s.isRoot || !s.state.isActive) continue;
          active++;
          if (s.state == SessionState.confirm) confirm++;
        }
        final outdated = latestRel == null
            ? 0
            : snap.machines
                .where((m) => isMachineUpgradeAvailable(m, latestRel))
                .length;
        final mcpPending = snap.machines.fold<int>(
          0,
          (sum, m) => sum + (m.mcpGateway?.pendingSyncSessions ?? 0),
        );
        final mcpActive = snap.machines.fold<int>(
          0,
          (sum, m) => sum + (m.mcpGateway?.activeSessions ?? 0),
        );
        return (
          connected: snap.connected,
          confirmCount: confirm,
          activeCount: active,
          outdatedDevicesCount: outdated,
          mcpPendingCount: mcpPending,
          mcpActiveSessionsCount: mcpActive,
        );
      }),
    );
    final mcpGatewayTab = ref
        .watch(mcpGatewayTabProvider)
        .clamp(kMcpTabRouting, kMcpTabCalls);
    final skillTab = ref
        .watch(skillTabProvider)
        .clamp(kSkillTabLibrary, kSkillTabAgents);
    final skillBadges = ref.watch(
      skillRepositoryProvider.select(
        (s) => (
          conflicts: s.totalConflictCount,
          pending: s.pendingSyncMachineCount,
        ),
      ),
    );
    final appUpdate = ref.watch(appUpdateControllerProvider);
    ref.listen<AppSettings>(settingsProvider, (prev, next) {
      if (prev?.autoCheckUpdates != next.autoCheckUpdates ||
          prev?.demoMode != next.demoMode ||
          prev?.ignoredUpdateTag != next.ignoredUpdateTag) {
        _syncAutoUpdateCheck(next);
      }
    });

    final confirmCount = shellStats.confirmCount;
    final activeCount = shellStats.activeCount;
    final outdatedDevicesCount = shellStats.outdatedDevicesCount;

    Widget shellBody;
    if (viewport != QingyaViewport.compact) {
      final collapsed =
          _sidebarCollapsedOverride ?? (viewport == QingyaViewport.medium);
      void toggleSidebar() =>
          setState(() => _sidebarCollapsedOverride = !collapsed);
      shellBody = Scaffold(
        backgroundColor: c.scaffold,
        body: _DesktopSidebarShell(
          collapsed: collapsed,
          sidebarBuilder: (context, labelOpacity) => _CollapsibleSidebar(
            index: index,
            gatewayTab: mcpGatewayTab,
            skillTab: skillTab,
            collapsed: collapsed,
            labelOpacity: labelOpacity,
            connected: shellStats.connected,
            confirmCount: confirmCount,
            activeCount: activeCount,
            outdatedDevicesCount: outdatedDevicesCount,
            mcpPendingCount: shellStats.mcpPendingCount,
            mcpActiveSessionsCount: shellStats.mcpActiveSessionsCount,
            skillConflictCount: skillBadges.conflicts,
            skillPendingCount: skillBadges.pending,
            activeConnection: activeConn,
            desktopMonitor: desktopMonitor,
            appUpdate: appUpdate,
            onTap: _onTap,
            onSelectGatewayTab: _onSelectGatewayTab,
            onSelectSkillTab: _onSelectSkillTab,
            onOpenCommandPalette: _openCommandPalette,
            onRefreshServer: () => unawaited(
              ref.read(statusRepositoryProvider.notifier).refresh(),
            ),
            onRestartLocalServer: () => unawaited(
              DesktopMonitorController.instance.restart(),
            ),
            onTapDesktopMonitor: _showDesktopMonitorSheet,
            onTapUpdateNotice: () {
              if (appUpdate.isReady) {
                final messenger = ScaffoldMessenger.maybeOf(context);
                unawaited(
                  ref
                      .read(appUpdateControllerProvider.notifier)
                      .installReady()
                      .then((err) {
                    if (err != null && mounted) {
                      messenger
                        ?..hideCurrentSnackBar()
                        ..showSnackBar(SnackBar(content: Text(err)));
                    }
                  }),
                );
              } else {
                _onTap(6);
              }
            },
          ),
          content: ColoredBox(
            color: c.scaffold,
            child: QingyaSidebarScope(
              collapsed: collapsed,
              onToggle: toggleSidebar,
              child: Stack(
                children: [
                  Positioned.fill(child: widget.navigationShell),
                  if (index != 6 && appUpdate.shouldShowFloatingBanner)
                    Positioned(
                      right: 18,
                      bottom: 18,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 360),
                        child: AppUpdateFloatingBanner(
                          onOpenSettings: () => _onTap(6),
                          onOpenChangelog: (ver) => unawaited(
                            showChangelogSheet(context, highlightVersion: ver),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    } else {
      final showDock = _isMobileRootTab && index < 4;
      final dockItems = <LiquidNavItem>[
        LiquidNavItem(
          label: _primaryDestinations[0].label,
          icon: _primaryDestinations[0].icon,
          activeIcon: _primaryDestinations[0].activeIcon,
        ),
        LiquidNavItem(
          label: _primaryDestinations[1].label,
          icon: _primaryDestinations[1].icon,
          activeIcon: _primaryDestinations[1].activeIcon,
          badgeCount: confirmCount > 0 ? confirmCount : 0,
          badgeColor: c.confirm,
        ),
        LiquidNavItem(
          label: isLocalMode
              ? _localMachineDestination.label
              : _primaryDestinations[2].label,
          icon: isLocalMode
              ? _localMachineDestination.icon
              : _primaryDestinations[2].icon,
          activeIcon: isLocalMode
              ? _localMachineDestination.activeIcon
              : _primaryDestinations[2].activeIcon,
          badgeCount: isLocalMode ? 0 : outdatedDevicesCount,
          badgeColor: c.working,
        ),
        LiquidNavItem(
          label: _primaryDestinations[3].label,
          icon: _primaryDestinations[3].icon,
          activeIcon: _primaryDestinations[3].activeIcon,
        ),
      ];

      shellBody = Scaffold(
        backgroundColor: c.scaffold,
        body: Stack(
          children: [
            Positioned.fill(
              child: RepaintBoundary(child: widget.navigationShell),
            ),
            if (appUpdate.shouldShowFloatingBanner)
              Positioned(
                left: 14,
                right: 14,
                bottom: (showDock ? 88.0 : 14.0) +
                    MediaQuery.paddingOf(context).bottom,
                child: AppUpdateFloatingBanner(
                  onOpenSettings: () =>
                      context.push('/mobile-settings?section=about'),
                  onOpenChangelog: (ver) => unawaited(
                    showChangelogSheet(context, highlightVersion: ver),
                  ),
                ),
              ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: IgnorePointer(
                ignoring: !showDock,
                child: Builder(
                  builder: (context) {
                    final disableAnim = QingyaMotion.isReduced(context);
                    return AnimatedSlide(
                      offset: showDock ? Offset.zero : const Offset(0, 1.3),
                      duration: disableAnim
                          ? Duration.zero
                          : const Duration(milliseconds: 240),
                      curve: Curves.easeOutCubic,
                      child: AnimatedOpacity(
                        opacity: showDock ? 1.0 : 0.0,
                        duration: disableAnim
                            ? Duration.zero
                            : const Duration(milliseconds: 180),
                        child: LiquidGlassNavBar(
                          items: dockItems,
                          currentIndex: index.clamp(0, 3),
                          onTap: _onTap,
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      );
    }

    // 全局挂载快捷键命令面板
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

const double _kSidebarCollapsedWidth = 69.0;
const double _kSidebarExpandedWidth = 220.0;
const double _kSidebarOuterPad = 12.0;
const double _kSidebarIconSlot = 44.0;
const double _kSidebarInnerExpandedWidth =
    _kSidebarExpandedWidth - _kSidebarOuterPad * 2 - 1.0;

class _MappedAnimation extends Animation<double>
    with AnimationWithParentMixin<double> {
  _MappedAnimation({
    required this.parent,
    required this.mapper,
  });

  @override
  final Animation<double> parent;
  final double Function(double value) mapper;

  @override
  double get value => mapper(parent.value);
}

/// 桌面端侧栏与主内容区的平移动画壳层：
/// - 动画期间锁定右侧主内容区宽度，只做 GPU 图层平移，避免每帧触发全页与图表重排重绘
/// - 收起时在动画开始适配一次较宽布局，展开时在动画结束后一次性收敛到目标宽度
/// - 侧栏与主内容区分别独立绘制边界，并用单个动画控制器同步驱动宽度、位移与文字淡入淡出
class _DesktopSidebarShell extends StatefulWidget {
  const _DesktopSidebarShell({
    required this.collapsed,
    required this.sidebarBuilder,
    required this.content,
  });

  final bool collapsed;
  final Widget Function(BuildContext context, Animation<double> labelOpacity)
      sidebarBuilder;
  final Widget content;

  @override
  State<_DesktopSidebarShell> createState() => _DesktopSidebarShellState();
}

class _DesktopSidebarShellState extends State<_DesktopSidebarShell>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final CurvedAnimation _curved;
  late final Animation<double> _labelOpacity;
  late double _fromProgress;
  late double _toProgress;
  bool _isAnimating = false;

  double get _currentProgress =>
      lerpDouble(_fromProgress, _toProgress, _curved.value) ?? _toProgress;

  double get _currentSidebarWidth =>
      lerpDouble(
        _kSidebarCollapsedWidth,
        _kSidebarExpandedWidth,
        _currentProgress,
      ) ??
      _kSidebarExpandedWidth;

  double get _currentLabelOpacity =>
      ((_currentProgress - 0.20) / 0.65).clamp(0.0, 1.0);

  @override
  void initState() {
    super.initState();
    _fromProgress = widget.collapsed ? 0.0 : 1.0;
    _toProgress = _fromProgress;
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
      value: 1.0,
    )..addStatusListener(_handleStatusChanged);
    _curved = CurvedAnimation(
      parent: _controller,
      curve: Curves.easeOutCubic,
    );
    _labelOpacity = _MappedAnimation(
      parent: _curved,
      mapper: (_) => _currentLabelOpacity,
    );
  }

  void _handleStatusChanged(AnimationStatus status) {
    if (status == AnimationStatus.completed && _isAnimating) {
      _fromProgress = _toProgress;
      if (mounted) {
        setState(() => _isAnimating = false);
      }
    }
  }

  @override
  void didUpdateWidget(covariant _DesktopSidebarShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.collapsed == widget.collapsed) return;

    final target = widget.collapsed ? 0.0 : 1.0;
    if (QingyaMotion.isReduced(context)) {
      _controller.stop();
      _fromProgress = target;
      _toProgress = target;
      _controller.value = 1.0;
      _isAnimating = false;
      return;
    }

    // 中途再次切换时从当前视觉位置平滑折返，不出现跳变
    _fromProgress = _currentProgress;
    _toProgress = target;
    _isAnimating = true;
    _controller.forward(from: 0.0);
  }

  @override
  void dispose() {
    _controller.removeStatusListener(_handleStatusChanged);
    _curved.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final sidebarBody = widget.sidebarBuilder(context, _labelOpacity);

    return LayoutBuilder(
      builder: (context, constraints) {
        final totalWidth = constraints.maxWidth;
        final totalHeight = constraints.maxHeight;
        final collapsedContentWidth = math.max(
          0.0,
          totalWidth - _kSidebarCollapsedWidth,
        );
        final expandedContentWidth = math.max(
          0.0,
          totalWidth - _kSidebarExpandedWidth,
        );
        final contentWidth = (_isAnimating || widget.collapsed)
            ? collapsedContentWidth
            : expandedContentWidth;

        return ClipRect(
          child: Stack(
            clipBehavior: Clip.hardEdge,
            children: [
              Positioned.fill(
                child: AnimatedBuilder(
                  animation: _curved,
                  child: Align(
                    alignment: Alignment.topLeft,
                    child: SizedBox(
                      width: contentWidth,
                      height: totalHeight,
                      child: RepaintBoundary(child: widget.content),
                    ),
                  ),
                  builder: (context, child) {
                    return Transform.translate(
                      offset: Offset(_currentSidebarWidth, 0),
                      child: child,
                    );
                  },
                ),
              ),
              Positioned(
                left: 0,
                top: 0,
                bottom: 0,
                child: RepaintBoundary(
                  child: AnimatedBuilder(
                    animation: _curved,
                    child: sidebarBody,
                    builder: (context, child) {
                      return Container(
                        width: _currentSidebarWidth,
                        decoration: BoxDecoration(
                          color: c.canvas,
                          border: Border(right: BorderSide(color: c.hairline)),
                        ),
                        child: child,
                      );
                    },
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 固定左侧图标槽位行：收起/展开时图标严格原地不动，仅右侧文字平滑显隐展开。
class _SidebarFixedSlotRow extends StatelessWidget {
  const _SidebarFixedSlotRow({
    required this.collapsed,
    required this.labelOpacity,
    required this.height,
    required this.leading,
    required this.trailing,
  });

  final bool collapsed;
  final Animation<double> labelOpacity;
  final double height;
  final Widget leading;
  final Widget trailing;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: height,
      child: ClipRect(
        child: OverflowBox(
          alignment: Alignment.centerLeft,
          minWidth: _kSidebarInnerExpandedWidth,
          maxWidth: _kSidebarInnerExpandedWidth,
          child: SizedBox(
            width: _kSidebarInnerExpandedWidth,
            height: height,
            child: Row(
              children: [
                SizedBox(
                  width: _kSidebarIconSlot,
                  height: height,
                  child: Center(child: leading),
                ),
                Expanded(
                  child: IgnorePointer(
                    ignoring: collapsed,
                    child: FadeTransition(
                      opacity: labelOpacity,
                      child: Padding(
                        padding: const EdgeInsets.only(right: 10),
                        child: trailing,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CollapsibleSidebar extends StatefulWidget {
  const _CollapsibleSidebar({
    required this.index,
    required this.gatewayTab,
    required this.skillTab,
    required this.collapsed,
    required this.labelOpacity,
    required this.connected,
    required this.confirmCount,
    required this.activeCount,
    required this.outdatedDevicesCount,
    required this.mcpPendingCount,
    required this.mcpActiveSessionsCount,
    required this.skillConflictCount,
    required this.skillPendingCount,
    required this.activeConnection,
    required this.desktopMonitor,
    required this.appUpdate,
    required this.onTap,
    required this.onSelectGatewayTab,
    required this.onSelectSkillTab,
    required this.onOpenCommandPalette,
    required this.onRefreshServer,
    required this.onRestartLocalServer,
    required this.onTapDesktopMonitor,
    required this.onTapUpdateNotice,
  });

  final int index;
  final int gatewayTab;
  final int skillTab;
  final bool collapsed;
  final Animation<double> labelOpacity;
  final bool connected;
  final int confirmCount;
  final int activeCount;
  final int outdatedDevicesCount;
  final int mcpPendingCount;
  final int mcpActiveSessionsCount;
  final int skillConflictCount;
  final int skillPendingCount;
  final ActiveConnection activeConnection;
  final DesktopMonitorState desktopMonitor;
  final AppUpdateState appUpdate;
  final ValueChanged<int> onTap;
  final ValueChanged<int> onSelectGatewayTab;
  final ValueChanged<int> onSelectSkillTab;
  final VoidCallback onOpenCommandPalette;
  final VoidCallback onRefreshServer;
  final VoidCallback onRestartLocalServer;
  final VoidCallback onTapDesktopMonitor;
  final VoidCallback onTapUpdateNotice;

  @override
  State<_CollapsibleSidebar> createState() => _CollapsibleSidebarState();
}

class _CollapsibleSidebarState extends State<_CollapsibleSidebar> {
  final GlobalKey _navStackKey = GlobalKey();
  final Map<String, GlobalKey> _itemKeys = <String, GlobalKey>{};
  double? _pillTop;
  double? _pillHeight;
  bool _hasAnimatedOnce = false;

  GlobalKey _keyFor(String id) => _itemKeys.putIfAbsent(id, GlobalKey.new);

  String? get _activeScrollNavId {
    final idx = widget.index;
    if (idx == 6) return null;
    if (idx == 7) return 'gateway_${widget.gatewayTab}';
    if (idx == 8) return 'skill_${widget.skillTab}';
    return 'branch_$idx';
  }

  @override
  void initState() {
    super.initState();
    _scheduleMeasure();
  }

  @override
  void didUpdateWidget(covariant _CollapsibleSidebar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.index != widget.index ||
        oldWidget.gatewayTab != widget.gatewayTab ||
        oldWidget.skillTab != widget.skillTab ||
        oldWidget.collapsed != widget.collapsed) {
      _scheduleMeasure();
    }
  }

  void _scheduleMeasure() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _measureActiveItem();
    });
  }

  void _measureActiveItem() {
    final activeId = _activeScrollNavId;
    if (activeId == null) {
      return;
    }
    final stackBox =
        _navStackKey.currentContext?.findRenderObject() as RenderBox?;
    final itemBox =
        _itemKeys[activeId]?.currentContext?.findRenderObject() as RenderBox?;
    if (stackBox == null ||
        itemBox == null ||
        !stackBox.attached ||
        !itemBox.attached) {
      return;
    }
    final offset = itemBox.localToGlobal(Offset.zero, ancestor: stackBox);
    final top = offset.dy;
    final height = math.max(0.0, itemBox.size.height - 2.0);
    if (height <= 0) return;
    if (_pillTop == null ||
        (_pillTop! - top).abs() > 0.5 ||
        (_pillHeight! - height).abs() > 0.5) {
      setState(() {
        _hasAnimatedOnce = _pillTop != null;
        _pillTop = top;
        _pillHeight = height;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final reducedMotion = QingyaMotion.isReduced(context);
    final isLocalMode = widget.activeConnection.isLocalMode;
    final localError = (widget.activeConnection.error ?? '').trim();
    final activeNavId = _activeScrollNavId;
    final hasMeasured = _pillTop != null && _pillHeight != null;
    final showScrollPill = hasMeasured && activeNavId != null;

    final index = widget.index;
    final gatewayTab = widget.gatewayTab;
    final collapsed = widget.collapsed;
    final labelOpacity = widget.labelOpacity;
    final connected = widget.connected;
    final confirmCount = widget.confirmCount;
    final activeCount = widget.activeCount;
    final outdatedDevicesCount = widget.outdatedDevicesCount;
    final mcpPendingCount = widget.mcpPendingCount;
    final mcpActiveSessionsCount = widget.mcpActiveSessionsCount;
    final skillConflictCount = widget.skillConflictCount;
    final skillPendingCount = widget.skillPendingCount;
    final activeConnection = widget.activeConnection;
    final desktopMonitor = widget.desktopMonitor;
    final appUpdate = widget.appUpdate;
    final onTap = widget.onTap;
    final onSelectGatewayTab = widget.onSelectGatewayTab;
    final onSelectSkillTab = widget.onSelectSkillTab;
    final onOpenCommandPalette = widget.onOpenCommandPalette;
    final onRefreshServer = widget.onRefreshServer;
    final onRestartLocalServer = widget.onRestartLocalServer;
    final onTapDesktopMonitor = widget.onTapDesktopMonitor;
    final onTapUpdateNotice = widget.onTapUpdateNotice;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 品牌标识（图标原地锚定，展开仅显文字与模式徽标，与顶栏中心线严格齐平）
        Padding(
          padding: const EdgeInsets.fromLTRB(
            _kSidebarOuterPad,
            10,
            _kSidebarOuterPad,
            12,
          ),
          child: Tooltip(
            message: isLocalMode ? '轻芽 · 本地单机' : '轻芽',
            child: _SidebarFixedSlotRow(
              collapsed: collapsed,
              labelOpacity: labelOpacity,
              height: 36,
              leading: const QingyaBrandMark(size: 28),
              trailing: Row(
                children: [
                  Flexible(
                    child: Text(
                      '轻芽',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w700,
                        color: c.textPrimary,
                        letterSpacing: -0.2,
                      ),
                    ),
                  ),
                  if (isLocalMode) ...[
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6.5,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: c.primarySoft,
                        borderRadius: BorderRadius.circular(QingyaRadius.pill),
                        border: Border.all(
                          color: c.primary.withValues(alpha: 0.22),
                        ),
                      ),
                      child: Text(
                        '本地单机',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: c.primary,
                          height: 1.1,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
        // 搜索触发条（图标原地锚定）
        Padding(
          padding: const EdgeInsets.fromLTRB(
            _kSidebarOuterPad,
            0,
            _kSidebarOuterPad,
            10,
          ),
          child: Tooltip(
            message: '快速搜索',
            child: Material(
              color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.78 : 0.9),
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              child: InkWell(
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
                hoverColor: c.surfaceHover,
                onTap: onOpenCommandPalette,
                child: _SidebarFixedSlotRow(
                  collapsed: collapsed,
                  labelOpacity: labelOpacity,
                  height: 36,
                  leading: Icon(
                    Icons.search_rounded,
                    size: 17,
                    color: c.textTertiary,
                  ),
                  trailing: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '搜索…',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: c.textTertiary,
                          ),
                        ),
                      ),
                      const KbdChip(label: 'Ctrl K'),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        // 分组导航区（监控 / 分析 / MCP 网关），矮屏自动平滑滚动不溢出；选中背景由弹性滑块纵向跟手过渡
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(
              _kSidebarOuterPad,
              2,
              _kSidebarOuterPad,
              8,
            ),
            child: Stack(
              key: _navStackKey,
              children: [
                if (hasMeasured)
                  MotionBuilder<Offset>(
                    motion: QingyaMotion.springSnappy,
                    value: Offset(_pillTop!, _pillHeight!),
                    converter: const OffsetMotionConverter(),
                    active: !reducedMotion && _hasAnimatedOnce,
                    builder: (context, metrics, _) {
                      final top = metrics.dx;
                      final height = metrics.dy.clamp(0.0, 64.0);
                      return Positioned(
                        left: 0,
                        right: 0,
                        top: top,
                        height: height,
                        child: IgnorePointer(
                          child: AnimatedOpacity(
                            opacity: showScrollPill ? 1.0 : 0.0,
                            duration: QingyaMotion.duration(
                              context,
                              QingyaMotion.fast,
                            ),
                            child: DecoratedBox(
                              key: const ValueKey('sidebar-spring-indicator'),
                              decoration: BoxDecoration(
                                color: c.isDark
                                    ? c.surfaceSubtle
                                    : c.surfaceSubtle.withValues(alpha: 0.94),
                                borderRadius:
                                    BorderRadius.circular(QingyaRadius.sm),
                                border: Border.all(
                                  color: c.isDark
                                      ? Colors.white.withValues(alpha: 0.07)
                                      : c.hairline.withValues(alpha: 0.72),
                                  width: 0.75,
                                ),
                              ),
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: Container(
                                  width: 2.5,
                                  height: 16,
                                  margin: const EdgeInsets.only(left: 1.5),
                                  decoration: BoxDecoration(
                                    color: c.primary,
                                    borderRadius: BorderRadius.circular(
                                      QingyaRadius.pill,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // 分组 1：监控
                    _SidebarGroupHeader(
                      title: '监控',
                      labelOpacity: labelOpacity,
                      showCollapsedDivider: false,
                    ),
                    for (var i = 0; i < 3; i++)
                      _SidebarTile(
                        key: _keyFor('branch_$i'),
                        destination: (i == 2 && isLocalMode)
                            ? _localMachineDestination
                            : _primaryDestinations[i],
                        selected: index == i,
                        useSharedIndicator: showScrollPill,
                        collapsed: collapsed,
                        labelOpacity: labelOpacity,
                        badgeCount: i == 1
                            ? (confirmCount > 0 ? confirmCount : activeCount)
                            : (i == 2 && !isLocalMode
                                ? outdatedDevicesCount
                                : 0),
                        badgeColor: i == 1 && confirmCount > 0
                            ? c.confirm
                            : (i == 2 && !isLocalMode && outdatedDevicesCount > 0
                                ? c.working
                                : null),
                        badgeSoft: i == 1 && confirmCount > 0
                            ? c.confirmSoft
                            : (i == 2 && !isLocalMode && outdatedDevicesCount > 0
                                ? c.workingSoft
                                : null),
                        onTap: () => onTap(i),
                      ),

                    // 分组 2：分析
                    const SizedBox(height: 8),
                    _SidebarGroupHeader(
                      title: '分析',
                      labelOpacity: labelOpacity,
                    ),
                    _SidebarTile(
                      key: _keyFor('branch_3'),
                      destination: _primaryDestinations[3],
                      selected: index == 3,
                      useSharedIndicator: showScrollPill,
                      collapsed: collapsed,
                      labelOpacity: labelOpacity,
                      badgeCount: 0,
                      onTap: () => onTap(3),
                    ),
                    _SidebarTile(
                      key: _keyFor('branch_5'),
                      destination: _secondaryDestinations[1],
                      selected: index == 5,
                      useSharedIndicator: showScrollPill,
                      collapsed: collapsed,
                      labelOpacity: labelOpacity,
                      badgeCount: 0,
                      onTap: () => onTap(5),
                    ),

                    // 分组 3：工作区（Agent代理 / MCP管理 / SKILL管理 / SKILL市场 / 项目覆写）
                    const SizedBox(height: 8),
                    _SidebarGroupHeader(
                      title: '工作区',
                      labelOpacity: labelOpacity,
                    ),
                    for (final (dest, kind, target) in _workspaceDestinations)
                      switch (kind) {
                        _WorkspaceNavKind.branch => _SidebarTile(
                            key: _keyFor('branch_$target'),
                            destination: dest,
                            selected: index == target,
                            useSharedIndicator: showScrollPill,
                            collapsed: collapsed,
                            labelOpacity: labelOpacity,
                            badgeCount: 0,
                            onTap: () => onTap(target),
                          ),
                        _WorkspaceNavKind.gateway => _SidebarTile(
                            key: _keyFor('gateway_$target'),
                            destination: dest,
                            selected: index == 7 && gatewayTab == target,
                            useSharedIndicator: showScrollPill,
                            collapsed: collapsed,
                            labelOpacity: labelOpacity,
                            badgeCount: 0,
                            onTap: () => onSelectGatewayTab(target),
                          ),
                        _WorkspaceNavKind.skill => _SidebarTile(
                            key: _keyFor('skill_$target'),
                            destination: dest,
                            selected: index == 8,
                            useSharedIndicator: showScrollPill,
                            collapsed: collapsed,
                            labelOpacity: labelOpacity,
                            badgeCount: target == kSkillTabLibrary
                                ? (skillConflictCount > 0
                                    ? skillConflictCount
                                    : skillPendingCount)
                                : 0,
                            badgeColor: target == kSkillTabLibrary
                                ? (skillConflictCount > 0
                                    ? c.confirm
                                    : (skillPendingCount > 0
                                        ? c.working
                                        : null))
                                : null,
                            badgeSoft: target == kSkillTabLibrary
                                ? (skillConflictCount > 0
                                    ? c.confirmSoft
                                    : (skillPendingCount > 0
                                        ? c.workingSoft
                                        : null))
                                : null,
                            onTap: () => onSelectSkillTab(target),
                          ),
                      },

                    // 分组 4：MCP 网关（实时路由 / 调用日志）
                    const SizedBox(height: 8),
                    _SidebarGroupHeader(
                      title: 'MCP 网关',
                      labelOpacity: labelOpacity,
                    ),
                    for (final (dest, gTab) in _gatewayDestinations)
                      _SidebarTile(
                        key: _keyFor('gateway_$gTab'),
                        destination: dest,
                        selected: index == 7 && gatewayTab == gTab,
                        useSharedIndicator: showScrollPill,
                        collapsed: collapsed,
                        labelOpacity: labelOpacity,
                        badgeCount: gTab == kMcpTabRouting
                            ? (mcpPendingCount > 0
                                ? mcpPendingCount
                                : mcpActiveSessionsCount)
                            : 0,
                        badgeColor: gTab == kMcpTabRouting
                            ? (mcpPendingCount > 0
                                ? c.working
                                : (mcpActiveSessionsCount > 0 ? c.done : null))
                            : null,
                        badgeSoft: gTab == kMcpTabRouting
                            ? (mcpPendingCount > 0
                                ? c.workingSoft
                                : (mcpActiveSessionsCount > 0
                                    ? c.doneSoft
                                    : null))
                            : null,
                        onTap: () => onSelectGatewayTab(gTab),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
        // 底部：设置入口 + 异常态提示行
        Padding(
          padding: const EdgeInsets.fromLTRB(
            _kSidebarOuterPad,
            6,
            _kSidebarOuterPad,
            12,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Divider(height: 1, indent: 6, endIndent: 6, color: c.divider),
              const SizedBox(height: 6),
              _SidebarTile(
                destination: _secondaryDestinations[2],
                selected: index == 6,
                collapsed: collapsed,
                labelOpacity: labelOpacity,
                badgeCount: (appUpdate.isDownloading || appUpdate.isReady) ? 1 : 0,
                badgeColor: appUpdate.isReady ? c.done : c.primary,
                badgeSoft: appUpdate.isReady ? c.doneSoft : c.primarySoft,
                onTap: () => onTap(6),
              ),
              if (appUpdate.isDownloading || appUpdate.isReady) ...[
                const SizedBox(height: 6),
                _SidebarStatusNotice(
                  collapsed: collapsed,
                  labelOpacity: labelOpacity,
                  dotColor: appUpdate.isReady ? c.done : c.primary,
                  label: appUpdate.isReady
                      ? '${appUpdate.tag} 已就绪，点击安装'
                      : (appUpdate.progressPercent != null
                          ? '后台下载 ${appUpdate.progressPercent}%'
                          : '正在优选更新源…'),
                  tooltip: appUpdate.isReady
                      ? '轻芽 ${appUpdate.tag} 安装包已就绪，点击立即安装'
                      : appUpdate.downloadDetailLabel,
                  onTap: onTapUpdateNotice,
                ),
              ],
              if (isLocalMode) ...[
                if (activeConnection.isStarting) ...[
                  const SizedBox(height: 6),
                  _SidebarStatusNotice(
                    collapsed: collapsed,
                    labelOpacity: labelOpacity,
                    dotColor: c.primary,
                    loading: true,
                    label: '正在启动本机服务…',
                    tooltip: '正在启动本机服务，请稍候',
                    onTap: onTapDesktopMonitor,
                  ),
                ] else if (localError.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  _SidebarStatusNotice(
                    collapsed: collapsed,
                    labelOpacity: labelOpacity,
                    dotColor: c.confirm,
                    label: '重试启动本机服务',
                    tooltip: localError,
                    onTap: onRestartLocalServer,
                  ),
                ] else if (!connected) ...[
                  const SizedBox(height: 6),
                  _SidebarStatusNotice(
                    collapsed: collapsed,
                    labelOpacity: labelOpacity,
                    dotColor: c.primary,
                    loading: true,
                    label: '正在连接本机服务…',
                    tooltip: '正在连接本机服务，点击重试',
                    onTap: onRefreshServer,
                  ),
                ],
              ] else ...[
                if (!connected) ...[
                  const SizedBox(height: 6),
                  _SidebarStatusNotice(
                    collapsed: collapsed,
                    labelOpacity: labelOpacity,
                    dotColor: c.confirm,
                    label: '服务未连接，点击重试',
                    tooltip: '服务连接已断开，点击重试',
                    onTap: onRefreshServer,
                  ),
                ],
                if (isDesktopMonitorSupported &&
                    (!desktopMonitor.running ||
                        (desktopMonitor.lastError ?? '').isNotEmpty)) ...[
                  const SizedBox(height: 6),
                  _SidebarStatusNotice(
                    collapsed: collapsed,
                    labelOpacity: labelOpacity,
                    dotColor: (desktopMonitor.lastError ?? '').isNotEmpty
                        ? c.confirm
                        : c.working,
                    label: desktopMonitor.statusLabel,
                    tooltip: '本机采集：${desktopMonitor.statusLabel}',
                    onTap: onTapDesktopMonitor,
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

class _SidebarStatusNotice extends StatelessWidget {
  const _SidebarStatusNotice({
    required this.collapsed,
    required this.labelOpacity,
    required this.dotColor,
    required this.label,
    required this.tooltip,
    required this.onTap,
    this.loading = false,
  });

  final bool collapsed;
  final Animation<double> labelOpacity;
  final Color dotColor;
  final String label;
  final String tooltip;
  final VoidCallback onTap;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: dotColor.withValues(alpha: c.isDark ? 0.16 : 0.10),
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        child: InkWell(
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          onTap: onTap,
          child: _SidebarFixedSlotRow(
            collapsed: collapsed,
            labelOpacity: labelOpacity,
            height: 34,
            leading: loading
                ? SizedBox(
                    width: 11,
                    height: 11,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.7,
                      color: dotColor,
                    ),
                  )
                : Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: dotColor,
                      shape: BoxShape.circle,
                    ),
                  ),
            trailing: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: dotColor,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SidebarGroupHeader extends StatelessWidget {
  const _SidebarGroupHeader({
    required this.title,
    required this.labelOpacity,
    this.showCollapsedDivider = true,
  });

  final String title;
  final Animation<double> labelOpacity;
  final bool showCollapsedDivider;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    // 固定 22px 高度：展开展示分组标题，收起平滑交叉淡入极细分隔线，保证图标零纵向跳动
    return SizedBox(
      height: 22,
      child: ClipRect(
        child: OverflowBox(
          alignment: Alignment.centerLeft,
          minWidth: _kSidebarInnerExpandedWidth,
          maxWidth: _kSidebarInnerExpandedWidth,
          child: SizedBox(
            width: _kSidebarInnerExpandedWidth,
            height: 22,
            child: AnimatedBuilder(
              animation: labelOpacity,
              builder: (context, _) {
                final v = labelOpacity.value.clamp(0.0, 1.0);
                return Stack(
                  alignment: Alignment.centerLeft,
                  children: [
                    if (showCollapsedDivider && v < 0.99)
                      Opacity(
                        opacity: (1.0 - v).clamp(0.0, 1.0),
                        child: SizedBox(
                          width: _kSidebarIconSlot,
                          child: Divider(
                            height: 1,
                            indent: 8,
                            endIndent: 8,
                            color: c.divider,
                          ),
                        ),
                      ),
                    if (v > 0.01)
                      Opacity(
                        opacity: v,
                        child: Padding(
                          padding: const EdgeInsets.only(left: 12, right: 8),
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: c.textTertiary,
                              letterSpacing: 0.2,
                            ),
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _SidebarTile extends StatelessWidget {
  const _SidebarTile({
    super.key,
    required this.destination,
    required this.selected,
    this.useSharedIndicator = false,
    required this.collapsed,
    required this.labelOpacity,
    required this.badgeCount,
    this.badgeColor,
    this.badgeSoft,
    required this.onTap,
  });

  final _NavDestination destination;
  final bool selected;
  final bool useSharedIndicator;
  final bool collapsed;
  final Animation<double> labelOpacity;
  final int badgeCount;
  final Color? badgeColor;
  final Color? badgeSoft;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final fg = selected ? c.textPrimary : c.textSecondary;
    final drawOwnBg = selected && !useSharedIndicator;

    final tile = Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: QingyaTapScale(
        onTap: onTap,
        pressedScale: 0.975,
        child: Material(
          color: drawOwnBg
              ? (c.isDark
                  ? c.surfaceSubtle
                  : c.surfaceSubtle.withValues(alpha: 0.92))
              : Colors.transparent,
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          child: InkWell(
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
            hoverColor: selected
                ? Colors.transparent
                : c.surfaceSubtle.withValues(alpha: 0.55),
            onTap: onTap,
            child: Stack(
              children: [
                if (drawOwnBg)
                  Positioned(
                    left: 1.5,
                    top: 9.5,
                    bottom: 9.5,
                    child: Container(
                      width: 2.5,
                      decoration: BoxDecoration(
                        color: c.primary,
                        borderRadius: BorderRadius.circular(QingyaRadius.pill),
                      ),
                    ),
                  ),
                _SidebarFixedSlotRow(
                  collapsed: collapsed,
                  labelOpacity: labelOpacity,
                  height: 35,
                  leading: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Icon(
                        selected ? destination.activeIcon : destination.icon,
                        size: 19,
                        color: fg,
                      ),
                      if (collapsed && badgeCount > 0)
                        Positioned(
                          right: -3,
                          top: -3,
                          child: Container(
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              color: badgeColor ?? c.primary,
                              shape: BoxShape.circle,
                            ),
                          ),
                        ),
                    ],
                  ),
                  trailing: Row(
                    children: [
                      Expanded(
                        child: Text(
                          destination.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight:
                                selected ? FontWeight.w600 : FontWeight.w500,
                            color: fg,
                          ),
                        ),
                      ),
                      if (badgeCount > 0)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: badgeSoft ?? c.surfaceHover,
                            borderRadius:
                                BorderRadius.circular(QingyaRadius.pill),
                          ),
                          child: Text(
                            '$badgeCount',
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              fontFeatures: kTabularFigures,
                              color: badgeColor ?? c.textSecondary,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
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
