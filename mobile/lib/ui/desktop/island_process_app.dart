import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../data/desktop/desktop_platform.dart';
import '../../data/desktop/island_ipc_client.dart';
import '../../data/desktop/island_ipc_models.dart';
import '../../data/desktop/island_models.dart';
import '../../domain/models.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import 'island_bar.dart';

/// 独立灵动岛子进程控制自身原生透明窗口的薄桥接层（支持单测注入桩）。
abstract class IslandWindowBridge {
  Future<bool> positionIsland({
    required double width,
    required double height,
    String monitorDevice = '',
    bool lockMonitor = false,
    bool ensureVisible = false,
  });

  Future<void> hideIsland();

  Future<void> exitIsland();
}

/// Win32 原生通道实现（对应 `qingya/island_window`）。
class NativeIslandWindowBridge implements IslandWindowBridge {
  const NativeIslandWindowBridge();

  static const MethodChannel _channel = MethodChannel('qingya/island_window');

  @override
  Future<bool> positionIsland({
    required double width,
    required double height,
    String monitorDevice = '',
    bool lockMonitor = false,
    bool ensureVisible = false,
  }) async {
    try {
      final res = await _channel.invokeMethod<bool>(
        'positionIsland',
        <String, Object>{
          'width': width,
          'height': height,
          'monitorDevice': monitorDevice,
          'lockMonitor': lockMonitor,
          'ensureVisible': ensureVisible,
        },
      );
      return res == true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> hideIsland() async {
    try {
      await _channel.invokeMethod<bool>('hideIsland');
    } catch (_) {}
  }

  @override
  Future<void> exitIsland() async {
    try {
      await _channel.invokeMethod<bool>('exitIsland');
    } catch (_) {}
  }
}

/// 启动独立的 Windows 灵动岛子进程应用（`qingya.exe --island`）。
Future<void> runIslandProcessApp(IslandProcessLaunchArgs launchArgs) async {
  const windowBridge = NativeIslandWindowBridge();
  if (!launchArgs.isValid) {
    await windowBridge.exitIsland();
    return;
  }

  final ipc = IslandIpcClient(
    port: launchArgs.port,
    token: launchArgs.token,
  );
  final connected = await ipc.connect();
  if (!connected) {
    await ipc.dispose();
    await windowBridge.exitIsland();
    return;
  }

  runApp(
    IslandProcessApp(
      ipcClient: ipc,
      windowBridge: windowBridge,
    ),
  );
}

/// 独立灵动岛进程根组件：复用现有 [IslandSurface]，完全隔离于主窗生命周期。
class IslandProcessApp extends StatefulWidget {
  const IslandProcessApp({
    super.key,
    required this.ipcClient,
    this.windowBridge = const NativeIslandWindowBridge(),
  });

  final IslandIpcClient ipcClient;
  final IslandWindowBridge windowBridge;

  @override
  State<IslandProcessApp> createState() => _IslandProcessAppState();
}

class _IslandProcessAppState extends State<IslandProcessApp> {
  IslandRemoteSnapshot _snapshot = const IslandRemoteSnapshot();
  bool _windowVisible = false;
  IslandPhase _phase = IslandPhase.strip;
  bool _pinned = false;
  bool _hovering = false;
  String? _activeAnnouncementId;
  bool _announcementHandled = false;
  double _appliedWinW = 0;
  double _appliedWinH = 0;
  int _morphGen = 0;
  bool _exiting = false;

  Timer? _collapseTimer;
  StreamSubscription<IslandRemoteSnapshot>? _snapSub;
  StreamSubscription<void>? _resetSub;
  StreamSubscription<void>? _shutdownSub;
  StreamSubscription<void>? _disconnectSub;

  @override
  void initState() {
    super.initState();
    _snapSub = widget.ipcClient.snapshots.listen(_onSnapshot);
    _resetSub = widget.ipcClient.resetRequests.listen((_) {
      _resetPresentationLocal();
    });
    _shutdownSub = widget.ipcClient.shutdownRequests.listen((_) {
      unawaited(_exitGracefully());
    });
    _disconnectSub = widget.ipcClient.disconnected.listen((_) {
      unawaited(_exitGracefully());
    });
    // 挂载完成后直接回放连接期已缓存的快照并通知主进程就绪，不依赖隐藏窗口的 vsync 帧回调。
    if (widget.ipcClient.isShutdownRequested ||
        widget.ipcClient.isDisconnected) {
      scheduleMicrotask(() => unawaited(_exitGracefully()));
      return;
    }
    final cached = widget.ipcClient.latestSnapshot;
    if (cached != null) {
      scheduleMicrotask(() {
        if (mounted && !_exiting) {
          _onSnapshot(cached);
        }
      });
    }
    widget.ipcClient.sendReady();
  }

  @override
  void dispose() {
    _collapseTimer?.cancel();
    unawaited(_snapSub?.cancel() ?? Future.value());
    unawaited(_resetSub?.cancel() ?? Future.value());
    unawaited(_shutdownSub?.cancel() ?? Future.value());
    unawaited(_disconnectSub?.cancel() ?? Future.value());
    super.dispose();
  }

  (double, double) _targetWindowSize({
    required IslandPhase phase,
    required bool hasAnnouncement,
    required bool hasSessions,
  }) {
    return switch (phase) {
      IslandPhase.hidden => (kIslandWindowStripWidth, kIslandWindowStripHeight),
      IslandPhase.strip => (kIslandWindowStripWidth, kIslandWindowStripHeight),
      IslandPhase.hover => (kIslandWindowHoverWidth, kIslandWindowHoverHeight),
      IslandPhase.card => hasAnnouncement
          ? (kIslandWindowAnnounceWidth, kIslandWindowAnnounceHeight)
          : (
              kIslandWindowCardWidth,
              hasSessions
                  ? kIslandWindowCardHeight
                  : kIslandCardHeightEmpty + 16,
            ),
    };
  }

  bool get _hasActiveAnnouncement =>
      _activeAnnouncementId != null &&
      _snapshot.announcement != null &&
      _snapshot.announcement!.line.trim().isNotEmpty;

  void _onSnapshot(IslandRemoteSnapshot next) {
    if (!mounted || _exiting) return;
    final prevHasSessions = _snapshot.sessions.isNotEmpty;
    _snapshot = next;

    if (next.resetPresentation) {
      _collapseTimer?.cancel();
      _morphGen++;
      _hovering = false;
      _pinned = false;
      _phase = IslandPhase.strip;
      _activeAnnouncementId = null;
      _announcementHandled = false;
    }

    final wantVisible = next.enabled && next.visible;
    if (!wantVisible) {
      _hideLocally();
      return;
    }

    final hasAnn = next.announcement != null &&
        next.announcement!.line.trim().isNotEmpty;
    final annId = hasAnn
        ? (next.announcementId?.trim().isNotEmpty == true
            ? next.announcementId!.trim()
            : '${next.announcement!.sessionKey}|${next.announcement!.state.name}')
        : null;

    if (!_windowVisible) {
      // 首次从隐藏变为可见：锁定主窗所在显示器并一步落位显示。
      _windowVisible = true;
      _collapseTimer?.cancel();
      if (hasAnn) {
        _activeAnnouncementId = annId;
        _announcementHandled = false;
        _pinned = false;
        _phase = IslandPhase.card;
      } else {
        _activeAnnouncementId = null;
        _announcementHandled = false;
        _pinned = false;
        _phase = IslandPhase.strip;
      }
      final size = _targetWindowSize(
        phase: _phase,
        hasAnnouncement: _hasActiveAnnouncement,
        hasSessions: next.sessions.isNotEmpty,
      );
      _appliedWinW = size.$1;
      _appliedWinH = size.$2;
      setState(() {});
      unawaited(
        widget.windowBridge.positionIsland(
          width: size.$1,
          height: size.$2,
          monitorDevice: next.monitorDevice,
          lockMonitor: true,
          ensureVisible: true,
        ),
      );
      return;
    }

    // 已经可见：处理新播报到达、播报结束或列表空/非空高度变化。
    if (hasAnn && annId != _activeAnnouncementId) {
      _activeAnnouncementId = annId;
      _announcementHandled = false;
      _pinned = false;
      _collapseTimer?.cancel();
      unawaited(
        _morphTo(
          targetPhase: IslandPhase.card,
          targetPinned: false,
          hasAnnouncement: true,
        ),
      );
      return;
    }

    if (!hasAnn && _activeAnnouncementId != null) {
      _activeAnnouncementId = null;
      _announcementHandled = false;
      if (_phase == IslandPhase.card && !_pinned) {
        unawaited(
          _morphTo(
            targetPhase: _hovering ? IslandPhase.hover : IslandPhase.strip,
            targetPinned: false,
            hasAnnouncement: false,
          ),
        );
        return;
      }
    }

    setState(() {});

    if (_phase == IslandPhase.card &&
        _pinned &&
        !_hasActiveAnnouncement &&
        prevHasSessions != next.sessions.isNotEmpty) {
      final size = _targetWindowSize(
        phase: IslandPhase.card,
        hasAnnouncement: false,
        hasSessions: next.sessions.isNotEmpty,
      );
      _appliedWinW = size.$1;
      _appliedWinH = size.$2;
      unawaited(
        widget.windowBridge.positionIsland(
          width: size.$1,
          height: size.$2,
          lockMonitor: false,
          ensureVisible: false,
        ),
      );
    }
  }

  void _resetPresentationLocal() {
    if (!mounted || _exiting) return;
    _collapseTimer?.cancel();
    _morphGen++;
    _hovering = false;
    _pinned = false;
    _activeAnnouncementId = null;
    _announcementHandled = false;
    _phase = IslandPhase.strip;
    setState(() {});
    if (_windowVisible) {
      final size = _targetWindowSize(
        phase: IslandPhase.strip,
        hasAnnouncement: false,
        hasSessions: _snapshot.sessions.isNotEmpty,
      );
      _appliedWinW = size.$1;
      _appliedWinH = size.$2;
      unawaited(
        widget.windowBridge.positionIsland(
          width: size.$1,
          height: size.$2,
          lockMonitor: false,
          ensureVisible: false,
        ),
      );
    }
  }

  void _hideLocally() {
    _collapseTimer?.cancel();
    _morphGen++;
    _hovering = false;
    _pinned = false;
    _activeAnnouncementId = null;
    _announcementHandled = false;
    _phase = IslandPhase.strip;
    _appliedWinW = 0;
    _appliedWinH = 0;
    final wasVisible = _windowVisible;
    _windowVisible = false;
    if (mounted) {
      setState(() {});
    }
    if (wasVisible) {
      unawaited(widget.windowBridge.hideIsland());
    }
  }

  /// 统一形变节奏：展开先放大原生窗口再切界面（防裁切），收起先播动画再缩窗口。
  Future<void> _morphTo({
    required IslandPhase targetPhase,
    required bool targetPinned,
    required bool hasAnnouncement,
  }) async {
    if (!mounted || _exiting || !_windowVisible) return;
    final gen = ++_morphGen;
    final size = _targetWindowSize(
      phase: targetPhase,
      hasAnnouncement: hasAnnouncement,
      hasSessions: _snapshot.sessions.isNotEmpty,
    );
    final curArea = _appliedWinW * _appliedWinH;
    final targetArea = size.$1 * size.$2;
    final expanding = targetArea >= curArea;

    if (expanding) {
      await widget.windowBridge.positionIsland(
        width: size.$1,
        height: size.$2,
        lockMonitor: false,
        ensureVisible: true,
      );
      if (!mounted || _exiting || !_windowVisible || gen != _morphGen) return;
      _appliedWinW = size.$1;
      _appliedWinH = size.$2;
      setState(() {
        _phase = targetPhase;
        _pinned = targetPinned;
      });
    } else {
      setState(() {
        _phase = targetPhase;
        _pinned = targetPinned;
      });
      final delayMs = _snapshot.reducedMotion
          ? 0
          : (targetPhase == IslandPhase.strip
              ? kIslandCollapseMs
              : kIslandCardCollapseMs);
      if (delayMs > 0) {
        await Future<void>.delayed(Duration(milliseconds: delayMs));
      }
      if (!mounted || _exiting || !_windowVisible || gen != _morphGen) return;
      _appliedWinW = size.$1;
      _appliedWinH = size.$2;
      await widget.windowBridge.positionIsland(
        width: size.$1,
        height: size.$2,
        lockMonitor: false,
        ensureVisible: false,
      );
    }
  }

  void _scheduleCollapse({
    required Duration delay,
    required VoidCallback action,
  }) {
    _collapseTimer?.cancel();
    _collapseTimer = Timer(delay, () {
      if (!mounted || _exiting || !_windowVisible) return;
      action();
    });
  }

  void _onHoverEnter() {
    if (!_windowVisible || _exiting) return;
    _hovering = true;
    _collapseTimer?.cancel();
    if (_pinned || _hasActiveAnnouncement) return;
    if (_phase == IslandPhase.strip) {
      unawaited(
        _morphTo(
          targetPhase: IslandPhase.hover,
          targetPinned: false,
          hasAnnouncement: false,
        ),
      );
    }
  }

  void _onHoverExit() {
    if (!_windowVisible || _exiting) return;
    _hovering = false;
    if (_hasActiveAnnouncement) return;
    if (_pinned && _phase == IslandPhase.card) {
      // 无焦点浮窗不会收到失焦回调；鼠标移出卡片后延迟自然收起到细条。
      _scheduleCollapse(
        delay: const Duration(seconds: 4),
        action: () {
          if (_hovering || _hasActiveAnnouncement || !_pinned) return;
          unawaited(
            _morphTo(
              targetPhase: IslandPhase.strip,
              targetPinned: false,
              hasAnnouncement: false,
            ),
          );
        },
      );
      return;
    }
    if (_phase == IslandPhase.hover) {
      _scheduleCollapse(
        delay: const Duration(milliseconds: 450),
        action: () {
          if (_hovering || _pinned || _hasActiveAnnouncement) return;
          unawaited(
            _morphTo(
              targetPhase: IslandPhase.strip,
              targetPinned: false,
              hasAnnouncement: false,
            ),
          );
        },
      );
    }
  }

  void _onTap() {
    if (!_windowVisible || _exiting) return;
    if (_hasActiveAnnouncement) {
      _finishAnnouncement(dismissed: true);
      return;
    }
    _collapseTimer?.cancel();
    if (!_pinned) {
      unawaited(
        _morphTo(
          targetPhase: IslandPhase.card,
          targetPinned: true,
          hasAnnouncement: false,
        ),
      );
      if (!_hovering) {
        _scheduleCollapse(
          delay: const Duration(seconds: 10),
          action: () {
            if (_hovering || _hasActiveAnnouncement || !_pinned) return;
            unawaited(
              _morphTo(
                targetPhase: IslandPhase.strip,
                targetPinned: false,
                hasAnnouncement: false,
              ),
            );
          },
        );
      }
    } else {
      unawaited(
        _morphTo(
          targetPhase: IslandPhase.hover,
          targetPinned: false,
          hasAnnouncement: false,
        ),
      );
      if (!_hovering) {
        _scheduleCollapse(
          delay: const Duration(seconds: 3),
          action: () {
            if (_hovering || _pinned || _hasActiveAnnouncement) return;
            unawaited(
              _morphTo(
                targetPhase: IslandPhase.strip,
                targetPinned: false,
                hasAnnouncement: false,
              ),
            );
          },
        );
      }
    }
  }

  void _onCollapse() {
    if (!_windowVisible || _exiting) return;
    if (_hasActiveAnnouncement) {
      _finishAnnouncement(dismissed: true);
      return;
    }
    _collapseTimer?.cancel();
    unawaited(
      _morphTo(
        targetPhase: IslandPhase.strip,
        targetPinned: false,
        hasAnnouncement: false,
      ),
    );
  }

  void _finishAnnouncement({required bool dismissed}) {
    if (_announcementHandled) return;
    _announcementHandled = true;
    _activeAnnouncementId = null;
    _snapshot = _snapshot.copyWith(clearAnnouncement: true);
    widget.ipcClient.sendAnnouncementFinished(dismissed: dismissed);
    unawaited(
      _morphTo(
        targetPhase: IslandPhase.hover,
        targetPinned: false,
        hasAnnouncement: false,
      ),
    );
    if (!_hovering) {
      _scheduleCollapse(
        delay: const Duration(seconds: 3),
        action: () {
          if (_hovering || _pinned || _hasActiveAnnouncement) return;
          unawaited(
            _morphTo(
              targetPhase: IslandPhase.strip,
              targetPinned: false,
              hasAnnouncement: false,
            ),
          );
        },
      );
    }
  }

  void _onOpenMain() {
    widget.ipcClient.sendOpenMain();
    _hideLocally();
  }

  void _onCloseIsland() {
    widget.ipcClient.sendCloseIsland();
    _hideLocally();
  }

  void _onOpenSession(Session session) {
    widget.ipcClient.sendOpenSession(
      machineId: session.machineId,
      agent: session.agent,
      sessionId: session.sessionId,
    );
    _hideLocally();
  }

  Future<void> _exitGracefully() async {
    if (_exiting) return;
    _exiting = true;
    _collapseTimer?.cancel();
    final subs = <StreamSubscription<dynamic>?>[
      _snapSub,
      _resetSub,
      _shutdownSub,
      _disconnectSub,
    ];
    _snapSub = null;
    _resetSub = null;
    _shutdownSub = null;
    _disconnectSub = null;
    for (final sub in subs) {
      if (sub != null) unawaited(sub.cancel());
    }
    await widget.windowBridge.hideIsland();
    await widget.ipcClient.dispose();
    await widget.windowBridge.exitIsland();
  }

  @override
  Widget build(BuildContext context) {
    final darkBase = QingyaTheme.dark();
    final transparentTheme = darkBase.copyWith(
      scaffoldBackgroundColor: Colors.transparent,
      canvasColor: Colors.transparent,
    );

    final vm = _windowVisible && _snapshot.enabled
        ? _snapshot.toViewModel(
            phase: _phase,
            pinned: _pinned,
            clearAnnouncement: !_hasActiveAnnouncement,
          )
        : const IslandViewModel(enabled: false, phase: IslandPhase.hidden);

    return MaterialApp(
      title: '轻芽灵动岛',
      debugShowCheckedModeBanner: false,
      color: Colors.transparent,
      theme: transparentTheme,
      darkTheme: transparentTheme,
      themeMode: ThemeMode.dark,
      home: QingyaMotionScope(
        reducedMotion: _snapshot.reducedMotion,
        child: TickerMode(
          enabled: _windowVisible && vm.isVisible,
          child: Scaffold(
            backgroundColor: Colors.transparent,
            body: !_windowVisible || !vm.isVisible
                ? const SizedBox.shrink()
                : OverflowBox(
                    alignment: Alignment.topCenter,
                    minWidth: 0,
                    maxWidth: double.infinity,
                    minHeight: 0,
                    maxHeight: double.infinity,
                    child: MouseRegion(
                      hitTestBehavior: HitTestBehavior.translucent,
                      onEnter: (_) => _onHoverEnter(),
                      onExit: (_) => _onHoverExit(),
                      child: Padding(
                        padding: _phase == IslandPhase.strip
                            ? const EdgeInsets.fromLTRB(6, 3, 6, 4)
                            : const EdgeInsets.only(top: 4),
                        child: IslandSurface(
                          viewModel: vm,
                          standalone: true,
                          onOpenSession: _onOpenSession,
                          onOpenMain: _onOpenMain,
                          onTap: _onTap,
                          onCollapse: _onCollapse,
                          onCloseIsland: _onCloseIsland,
                          onAnnouncementFinished: () =>
                              _finishAnnouncement(dismissed: false),
                        ),
                      ),
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}
