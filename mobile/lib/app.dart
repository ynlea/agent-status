import 'dart:async';

import 'package:animations/animations.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'data/desktop/desktop_platform.dart';
import 'data/desktop/window_controller.dart';
import 'data/monitor/monitor_bridge.dart';
import 'data/prefs/settings_store.dart';
import 'data/repo/live_refresh_coordinator.dart';
import 'data/repo/mcp_repository.dart';
import 'data/repo/skill_repository.dart';
import 'data/repo/status_repository.dart';
import 'domain/models.dart';
import 'theme/qingya_motion.dart';
import 'theme/qingya_theme.dart';
import 'theme/qingya_theme_reveal.dart';
import 'ui/desktop/desktop_host.dart';
import 'ui/pages/agents_page.dart';
import 'ui/pages/devices_page.dart';
import 'ui/pages/home_page.dart';
import 'ui/pages/island_preview_page.dart';
import 'ui/pages/mcp_gateway_page.dart';
import 'ui/pages/projects_page.dart';
import 'ui/pages/quotas_page.dart';
import 'ui/pages/request_records_page.dart';
import 'ui/pages/session_detail_page.dart';
import 'ui/pages/sessions_page.dart';
import 'ui/pages/settings_page.dart';
import 'ui/pages/skills_page.dart';
import 'ui/pages/usage_page.dart';
import 'ui/pages/welcome_page.dart';
import 'ui/shell/main_shell.dart';
import 'ui/shell/responsive_layout.dart';
import 'ui/widgets/common/global_notice.dart';
import 'ui/widgets/common/smooth_scroll.dart';

final rootNavigatorKey = GlobalKey<NavigatorState>();

final routerProvider = Provider<GoRouter>((ref) {
  final configured = ref.watch(settingsProvider.select((s) => s.isConfigured));

  return GoRouter(
    navigatorKey: rootNavigatorKey,
    initialLocation: configured ? '/home' : '/welcome',
    refreshListenable: _SettingsRefresh(ref),
    redirect: (context, state) {
      final loc = state.matchedLocation;
      final loggingIn = loc == '/welcome' || loc == '/setup';
      if (!configured && !loggingIn) return '/welcome';
      if (configured && loc == '/welcome') return '/home';
      return null;
    },
    routes: [
      GoRoute(
        path: '/welcome',
        builder: (_, __) => const WelcomePage(),
      ),
      GoRoute(
        path: '/setup',
        builder: (_, __) => const SetupPage(),
      ),
      GoRoute(
        path: '/island-preview',
        builder: (_, __) => const IslandPreviewPage(),
      ),
      GoRoute(
        path: '/sessions/:machineId/:agent/:sessionId',
        builder: (_, state) => SessionDetailPage(
          machineId: state.pathParameters['machineId']!,
          agent: state.pathParameters['agent']!,
          sessionId: state.pathParameters['sessionId']!,
        ),
      ),
      // 手机端顶层推入路由（独立于底部栏分支，避免跨分支 push 冲突并保留原页滚动位置）
      GoRoute(
        path: '/history',
        builder: (_, __) => const SessionHistoryListPage(),
      ),
      GoRoute(
        path: '/device/:machineId',
        builder: (_, state) => DeviceDetailPage(
          machineId: state.pathParameters['machineId']!,
        ),
      ),
      GoRoute(
        path: '/mobile-quotas',
        builder: (_, __) => const QuotasPage(),
      ),
      GoRoute(
        path: '/mobile-records',
        builder: (_, __) => const RequestRecordsPage(),
      ),
      GoRoute(
        path: '/mobile-agents',
        builder: (_, state) => AgentsPage(
          initialMachineId: state.uri.queryParameters['machine'],
        ),
      ),
      GoRoute(
        path: '/mobile-projects',
        builder: (_, state) => ProjectsPage(
          initialMachineId: state.uri.queryParameters['machine'],
        ),
      ),
      GoRoute(
        path: '/mobile-gateway',
        builder: (_, state) => McpGatewayPage(
          initialMachineId: state.uri.queryParameters['machine'],
          initialTab: parseMcpTabParam(state.uri.queryParameters['tab']),
        ),
      ),
      GoRoute(
        path: '/mobile-skills',
        builder: (_, state) => SkillsPage(
          initialMachineId: state.uri.queryParameters['machine'],
          initialTab: parseSkillTabParam(state.uri.queryParameters['tab']),
        ),
      ),
      GoRoute(
        path: '/mobile-settings',
        builder: (_, state) => SettingsPage(
          section: parseSettingsSection(state.uri.queryParameters['section']),
        ),
      ),
      StatefulShellRoute(
        builder: (context, state, navigationShell) {
          return MainShell(
            navigationShell: navigationShell,
            location: state.matchedLocation,
          );
        },
        navigatorContainerBuilder: (context, navigationShell, children) {
          return _AnimatedBranchContainer(
            currentIndex: navigationShell.currentIndex,
            children: children,
          );
        },
        branches: [
          // 0: 今日总览
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/home',
                builder: (_, __) => const HomePage(),
              ),
            ],
          ),
          // 1: 实时会话（默认实时优先，历史独立子页）
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/sessions',
                builder: (_, __) => const SessionsPage(),
                routes: [
                  GoRoute(
                    path: 'history',
                    builder: (_, __) => const SessionHistoryListPage(),
                  ),
                ],
              ),
            ],
          ),
          // 2: 设备管理
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/devices',
                builder: (_, __) => const DevicesPage(),
                routes: [
                  GoRoute(
                    path: ':machineId',
                    builder: (_, state) => DeviceDetailPage(
                      machineId: state.pathParameters['machineId']!,
                    ),
                    routes: [
                      GoRoute(
                        path: 'sessions/:agent/:sessionId',
                        parentNavigatorKey: rootNavigatorKey,
                        builder: (_, state) => SessionDetailPage(
                          machineId: state.pathParameters['machineId']!,
                          agent: state.pathParameters['agent']!,
                          sessionId: state.pathParameters['sessionId']!,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
          // 3: 用量分析
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/usage',
                builder: (_, __) => const UsagePage(),
              ),
            ],
          ),
          // 4: 订阅额度（桌面侧栏直达 / 手机由顶栏快捷按钮或预警条进入）
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/quotas',
                builder: (_, __) => const QuotasPage(),
              ),
            ],
          ),
          // 5: 调用记录（桌面侧栏直达 / 手机由用量与会话下钻进入）
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/records',
                builder: (_, __) =>
                    const RequestRecordsPage(managedByShell: true),
              ),
            ],
          ),
          // 6: 设置（桌面侧栏底部 / 手机由顶栏右上角图标进入，支持 ?section=<name> 直达二级子页）
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/settings',
                builder: (_, state) => SettingsPage(
                  section:
                      parseSettingsSection(state.uri.queryParameters['section']),
                ),
              ),
            ],
          ),
          // 7: MCP 网关（桌面侧栏分组直达，支持 ?machine=<id>&tab=<name> 深链）
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/gateway',
                builder: (_, state) => McpGatewayPage(
                  initialMachineId: state.uri.queryParameters['machine'],
                  initialTab:
                      parseMcpTabParam(state.uri.queryParameters['tab']),
                  managedByShell: true,
                ),
              ),
            ],
          ),
          // 8: 技能管理（桌面侧栏分组直达，支持 ?machine=<id>&tab=<library|discover> 深链）
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/skills',
                builder: (_, state) => SkillsPage(
                  initialMachineId: state.uri.queryParameters['machine'],
                  initialTab:
                      parseSkillTabParam(state.uri.queryParameters['tab']),
                  managedByShell: true,
                ),
              ),
            ],
          ),
          // 9: 共用「代理」页（合并 MCP 客户端接入与技能代理接管）
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/agents',
                builder: (_, state) => AgentsPage(
                  initialMachineId: state.uri.queryParameters['machine'],
                  managedByShell: true,
                ),
              ),
            ],
          ),
          // 10: 共用「项目」页（合并 MCP 专属工具服务与项目级技能）
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/projects',
                builder: (_, state) => ProjectsPage(
                  initialMachineId: state.uri.queryParameters['machine'],
                  managedByShell: true,
                ),
              ),
            ],
          ),
        ],
      ),
    ],
  );
});

class _SettingsRefresh extends ChangeNotifier {
  _SettingsRefresh(this.ref) {
    ref.listen<bool>(
      settingsProvider.select((s) => s.isConfigured),
      (_, __) => notifyListeners(),
    );
  }

  final Ref ref;
}

class QingyaApp extends ConsumerStatefulWidget {
  const QingyaApp({super.key, this.theme, this.darkTheme});

  final ThemeData? theme;
  final ThemeData? darkTheme;

  @override
  ConsumerState<QingyaApp> createState() => _QingyaAppState();
}

class _QingyaAppState extends ConsumerState<QingyaApp> {
  final QingyaThemeRevealController _themeRevealController =
      QingyaThemeRevealController();
  Brightness _lastPlatformBrightness = Brightness.light;
  bool _lastReducedMotion = false;
  bool _revealInteractionActive = false;

  void _handleThemeRevealChanged(bool active) {
    if (_revealInteractionActive == active) return;
    _revealInteractionActive = active;
    if (active) {
      UiInteractionGate.instance.beginInteraction();
    } else {
      UiInteractionGate.instance.endInteraction();
    }
  }

  @override
  void dispose() {
    _handleThemeRevealChanged(false);
    super.dispose();
  }

  void _openSession(Session session) {
    unawaited(
      _openSessionByIds(
        machineId: session.machineId,
        agent: session.agent,
        sessionId: session.sessionId,
      ),
    );
  }

  Future<void> _openSessionByIds({
    required String machineId,
    required String agent,
    required String sessionId,
  }) async {
    if (!ref.read(settingsProvider).isConfigured) return;
    await QingyaWindowController.instance.showMain();
    unawaited(ref.read(statusRepositoryProvider.notifier).softRefresh());
    final router = ref.read(routerProvider);
    final path =
        '/sessions/${Uri.encodeComponent(machineId)}/${Uri.encodeComponent(agent)}/${Uri.encodeComponent(sessionId)}';
    router.go('/sessions');
    await Future<void>.delayed(const Duration(milliseconds: 16));
    router.push(path);
  }

  Brightness _resolveBrightness(
    AppThemeMode mode,
    Brightness platformBrightness,
  ) {
    return switch (mode) {
      AppThemeMode.light => Brightness.light,
      AppThemeMode.dark => Brightness.dark,
      AppThemeMode.system => platformBrightness,
    };
  }

  void _toggleTheme({Offset? origin}) {
    final cur = ref.read(settingsProvider);
    final currentBrightness =
        _resolveBrightness(cur.themeMode, _lastPlatformBrightness);
    final next = currentBrightness == Brightness.dark
        ? AppThemeMode.light
        : AppThemeMode.dark;
    _setThemeMode(next, origin: origin);
  }

  void _setThemeMode(AppThemeMode next, {Offset? origin}) {
    final cur = ref.read(settingsProvider);
    if (cur.themeMode == next) return;

    final currentBrightness =
        _resolveBrightness(cur.themeMode, _lastPlatformBrightness);
    final nextBrightness = _resolveBrightness(next, _lastPlatformBrightness);

    void commit() {
      final latest = ref.read(settingsProvider);
      if (latest.themeMode == next) return;
      unawaited(
        ref.read(settingsProvider.notifier).save(
              latest.copyWith(themeMode: next),
            ),
      );
    }

    // 实际呈现明暗未变（如系统浅色下从「跟随系统」切为「浅色」）时直接保存即可。
    if (currentBrightness == nextBrightness) {
      commit();
      return;
    }

    final reduced = _lastReducedMotion || cur.reducedMotion;
    _themeRevealController.trigger(
      origin: origin,
      reducedMotion: reduced,
      onSwitchTheme: commit,
    );
  }

  @override
  Widget build(BuildContext context) {
    final router = ref.watch(routerProvider);
    final themeMode = ref.watch(
      settingsProvider.select((s) => s.themeMode),
    );
    final colorPreset = ref.watch(
      settingsProvider.select((s) => s.colorPreset),
    );
    final reducedMotionPref = ref.watch(
      settingsProvider.select((s) => s.reducedMotion),
    );
    return QingyaThemeRevealHost(
      controller: _themeRevealController,
      onRevealingChanged: _handleThemeRevealChanged,
      builder: (context, isRevealing) {
        final systemDisableAnimations =
            MediaQuery.maybeDisableAnimationsOf(context) ??
                WidgetsBinding.instance.platformDispatcher
                    .accessibilityFeatures.disableAnimations;
        final instantThemeSwitch =
            isRevealing || reducedMotionPref || systemDisableAnimations;
        return MaterialApp.router(
          title: '轻芽',
          scaffoldMessengerKey: rootScaffoldMessengerKey,
          debugShowCheckedModeBanner: false,
          scrollBehavior: const QingyaScrollBehavior(),
          theme: widget.theme ?? QingyaTheme.light(preset: colorPreset),
          darkTheme: widget.darkTheme ?? QingyaTheme.dark(preset: colorPreset),
          themeAnimationDuration:
              instantThemeSwitch ? Duration.zero : kThemeAnimationDuration,
          themeMode: switch (themeMode) {
            AppThemeMode.system => ThemeMode.system,
            AppThemeMode.light => ThemeMode.light,
            AppThemeMode.dark => ThemeMode.dark,
          },
          routerConfig: router,
          builder: (context, child) {
            final mq = MediaQuery.of(context);
            final effectiveReduced = mq.disableAnimations || reducedMotionPref;
            _lastPlatformBrightness = mq.platformBrightness;
            _lastReducedMotion = effectiveReduced;
            final scale = mq.textScaler.scale(14) / 14.0;
            final clamped = scale.clamp(0.9, 1.25);
            final isDark = Theme.of(context).brightness == Brightness.dark;
            final overlayStyle = SystemUiOverlayStyle(
              statusBarColor: Colors.transparent,
              statusBarIconBrightness:
                  isDark ? Brightness.light : Brightness.dark,
              statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
              systemNavigationBarColor: Colors.transparent,
              systemNavigationBarDividerColor: Colors.transparent,
              systemNavigationBarIconBrightness:
                  isDark ? Brightness.light : Brightness.dark,
              systemNavigationBarContrastEnforced: false,
            );
            final content = QingyaMotionScope(
              reducedMotion: effectiveReduced,
              child: QingyaThemeToggleScope(
                onToggle: _toggleTheme,
                onSetThemeMode: _setThemeMode,
                child: AnnotatedRegion<SystemUiOverlayStyle>(
                  value: overlayStyle,
                  child: _MobileNotificationHost(
                    onOpenSessionByIds: (machineId, agent, sessionId) =>
                        unawaited(
                      _openSessionByIds(
                        machineId: machineId,
                        agent: agent,
                        sessionId: sessionId,
                      ),
                    ),
                    child: DesktopHost(
                      onOpenSession: _openSession,
                      onOpenSessionByIds: (machineId, agent, sessionId) =>
                          unawaited(
                        _openSessionByIds(
                          machineId: machineId,
                          agent: agent,
                          sessionId: sessionId,
                        ),
                      ),
                      child: NotificationListener<ScrollNotification>(
                        onNotification: (notification) {
                          UiInteractionGate.instance
                              .onScrollNotification(notification);
                          return false;
                        },
                        child: child ?? const SizedBox.shrink(),
                      ),
                    ),
                  ),
                ),
              ),
            );
            final needsMqOverride =
                clamped != scale || effectiveReduced != mq.disableAnimations;
            if (!needsMqOverride) return content;
            return MediaQuery(
              data: mq.copyWith(
                textScaler: clamped == scale
                    ? mq.textScaler
                    : TextScaler.linear(clamped),
                disableAnimations: effectiveReduced,
              ),
              child: content,
            );
          },
        );
      },
    );
  }
}

/// 手机端系统通知点击宿主：消费冷启动暂存目标并监听热启动点击事件，直达对应会话详情页。
class _MobileNotificationHost extends StatefulWidget {
  const _MobileNotificationHost({
    required this.child,
    required this.onOpenSessionByIds,
  });

  final Widget child;
  final void Function(String machineId, String agent, String sessionId)
      onOpenSessionByIds;

  @override
  State<_MobileNotificationHost> createState() =>
      _MobileNotificationHostState();
}

class _MobileNotificationHostState extends State<_MobileNotificationHost> {
  StreamSubscription<MobileNotificationTarget>? _tapSub;

  @override
  void initState() {
    super.initState();
    _tapSub = MonitorBridge.notificationTaps.listen(_dispatch);
    unawaited(_consumeColdStartTarget());
  }

  Future<void> _consumeColdStartTarget() async {
    final pending = await MonitorBridge.initNotificationTapListener();
    if (!mounted || pending == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _dispatch(pending);
    });
  }

  void _dispatch(MobileNotificationTarget target) {
    if (!mounted || !target.isValid) return;
    widget.onOpenSessionByIds(target.machineId, target.agent, target.sessionId);
  }

  @override
  void dispose() {
    unawaited(_tapSub?.cancel() ?? Future.value());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// 主导航分支柔和切换容器：
/// - 切换时提供轻淡入与微幅上浮过渡，与悬浮毛玻璃底栏动效保持一致
/// - 过渡完成后将非当前分支设为 Offstage，既保留各页滚动位置又避免额外绘制开销
class _AnimatedBranchContainer extends StatefulWidget {
  const _AnimatedBranchContainer({
    required this.currentIndex,
    required this.children,
  });

  final int currentIndex;
  final List<Widget> children;

  @override
  State<_AnimatedBranchContainer> createState() =>
      _AnimatedBranchContainerState();
}

class _AnimatedBranchContainerState extends State<_AnimatedBranchContainer>
    with SingleTickerProviderStateMixin {
  /// 前台最多保活的最近访问页签数，避免 11 个页面全部离屏常驻占用大量内存与图形缓存。
  static const int _maxWarmBranches = 3;

  late final AnimationController _controller;
  final List<int> _warmBranchOrder = <int>[];
  StreamSubscription<DesktopWindowMode>? _desktopModeSub;
  int? _exitingIndex;
  bool _transitionBusy = false;

  void _touchBranch(int index) {
    _warmBranchOrder.remove(index);
    _warmBranchOrder.add(index);
    _trimWarmBranches();
  }

  void _trimWarmBranches() {
    while (_warmBranchOrder.length > _maxWarmBranches) {
      final candidate = _warmBranchOrder.indexWhere(
        (i) => i != widget.currentIndex && i != _exitingIndex,
      );
      if (candidate < 0) break;
      _warmBranchOrder.removeAt(candidate);
    }
  }

  void _evictBackgroundBranches() {
    final before = _warmBranchOrder.length;
    _warmBranchOrder.removeWhere((i) => i != widget.currentIndex);
    final hadExiting = _exitingIndex != null;
    if (hadExiting) {
      _exitingIndex = null;
      _controller.stop();
      _controller.value = 1.0;
      _endTransitionGate();
    }
    if ((_warmBranchOrder.length != before || hadExiting) && mounted) {
      setState(() {});
    }
  }

  void _endTransitionGate() {
    if (!_transitionBusy) return;
    _transitionBusy = false;
    UiInteractionGate.instance.endInteraction();
  }

  @override
  void initState() {
    super.initState();
    _touchBranch(widget.currentIndex);
    if (isQingyaDesktop) {
      _desktopModeSub = QingyaWindowController.instance.modeStream.listen(
        (mode) {
          if (mode != DesktopWindowMode.normal) {
            _evictBackgroundBranches();
          }
        },
      );
    }
    _controller = AnimationController(
      vsync: this,
      duration: QingyaMotion.standard,
      value: 1.0,
    )..addStatusListener((status) {
        if (status == AnimationStatus.completed ||
            status == AnimationStatus.dismissed) {
          _endTransitionGate();
          if (status == AnimationStatus.completed && _exitingIndex != null) {
            if (mounted) {
              setState(() {
                _exitingIndex = null;
                _trimWarmBranches();
              });
            }
          }
        }
      });
  }

  @override
  void didUpdateWidget(covariant _AnimatedBranchContainer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.currentIndex != widget.currentIndex) {
      _touchBranch(widget.currentIndex);
      if (QingyaMotion.isReduced(context)) {
        _exitingIndex = null;
        _controller.value = 1.0;
        _endTransitionGate();
        _trimWarmBranches();
      } else {
        _exitingIndex = oldWidget.currentIndex;
        if (!_transitionBusy) {
          _transitionBusy = true;
          UiInteractionGate.instance.beginInteraction();
        }
        _controller.forward(from: 0.0);
      }
    }
  }

  @override
  void dispose() {
    unawaited(_desktopModeSub?.cancel() ?? Future.value());
    _endTransitionGate();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final wide = isWideLayout(context);
    final mountedIndices = <int>{
      ..._warmBranchOrder,
      widget.currentIndex,
      if (_exitingIndex != null) _exitingIndex!,
    };
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final value = _controller.value.clamp(0.0, 1.0);
        return Stack(
          fit: StackFit.expand,
          children: [
            for (var i = 0; i < widget.children.length; i++)
              if (mountedIndices.contains(i))
                KeyedSubtree(
                  key: ValueKey('shell-branch-$i'),
                  child: _buildBranch(i, progress: value, wide: wide),
                ),
          ],
        );
      },
    );
  }

  Widget _buildBranch(
    int index, {
    required double progress,
    required bool wide,
  }) {
    final isCurrent = index == widget.currentIndex;
    final isExiting = index == _exitingIndex && !isCurrent && progress < 1.0;
    final visible = isCurrent || isExiting;

    Widget child = TickerMode(
      enabled: isCurrent,
      child: IgnorePointer(
        ignoring: !isCurrent,
        child: widget.children[index],
      ),
    );

    if (visible && progress < 1.0) {
      if (isCurrent) {
        child = FadeThroughTransition(
          animation: _controller,
          secondaryAnimation: kAlwaysDismissedAnimation,
          fillColor: Colors.transparent,
          child: wide
              ? child
              : FractionalTranslation(
                  translation: Offset(
                    0,
                    (1.0 - Curves.easeOutCubic.transform(progress)) * 0.010,
                  ),
                  child: child,
                ),
        );
      } else if (isExiting) {
        child = FadeThroughTransition(
          animation: kAlwaysCompleteAnimation,
          secondaryAnimation: _controller,
          fillColor: Colors.transparent,
          child: child,
        );
      }
    }

    return Offstage(
      offstage: !visible,
      child: ShellBranchScope(
        visible: visible,
        child: ExcludeFocus(
          excluding: !visible,
          child: ExcludeSemantics(
            excluding: !visible,
            child: _FrozenTheme(
              frozen: !visible,
              child: _FrozenConstraints(
                frozen: !visible,
                child: child,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 隐藏期间冻结 Theme 传播：配合 [Offstage] 使用，切换深浅主题时仅重建当前可见页签，
/// 后台隐藏页签切回前台时再同步最新 Theme，消除一次性重建十余个隐藏页的卡顿。
class _FrozenTheme extends StatefulWidget {
  const _FrozenTheme({
    required this.frozen,
    required this.child,
  });

  final bool frozen;
  final Widget child;

  @override
  State<_FrozenTheme> createState() => _FrozenThemeState();
}

class _FrozenThemeState extends State<_FrozenTheme> {
  ThemeData? _frozenTheme;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!widget.frozen || _frozenTheme == null) {
      _frozenTheme = Theme.of(context);
    }
  }

  @override
  void didUpdateWidget(covariant _FrozenTheme oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.frozen && !widget.frozen) {
      _frozenTheme = Theme.of(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = widget.frozen
        ? (_frozenTheme ?? Theme.of(context))
        : Theme.of(context);
    if (!widget.frozen) {
      _frozenTheme = theme;
    }
    return Theme(
      data: theme,
      child: widget.child,
    );
  }
}

/// 隐藏期间冻结布局约束：配合 [Offstage] 使用，父级宽度变化时不触发后台页签重排。
class _FrozenConstraints extends SingleChildRenderObjectWidget {
  const _FrozenConstraints({
    required this.frozen,
    super.child,
  });

  final bool frozen;

  @override
  _RenderFrozenConstraints createRenderObject(BuildContext context) {
    return _RenderFrozenConstraints(frozen: frozen);
  }

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderFrozenConstraints renderObject,
  ) {
    renderObject.frozen = frozen;
  }
}

class _RenderFrozenConstraints extends RenderProxyBox {
  _RenderFrozenConstraints({required bool frozen}) : _frozen = frozen;

  bool _frozen;
  BoxConstraints? _frozenConstraints;

  bool get frozen => _frozen;
  set frozen(bool value) {
    if (value == _frozen) return;
    _frozen = value;
    if (!_frozen) {
      markNeedsLayout();
    }
  }

  @override
  set child(RenderBox? value) {
    if (value != child) {
      _frozenConstraints = null;
    }
    super.child = value;
  }

  @override
  void performLayout() {
    final c = child;
    if (c == null) {
      size = constraints.smallest;
      return;
    }
    if (_frozen && _frozenConstraints != null) {
      c.layout(_frozenConstraints!, parentUsesSize: true);
      size = constraints.constrain(c.size);
    } else {
      _frozenConstraints = constraints;
      c.layout(constraints, parentUsesSize: true);
      size = c.size;
    }
  }
}
