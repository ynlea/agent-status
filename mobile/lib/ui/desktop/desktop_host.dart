import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/desktop/desktop_notification_models.dart';
import '../../data/desktop/desktop_notifier.dart';
import '../../data/desktop/desktop_notifier_controller.dart';
import '../../data/desktop/desktop_platform.dart';
import '../../data/desktop/island_controller.dart';
import '../../data/desktop/tray_controller.dart';
import '../../data/desktop/window_controller.dart';
import '../../data/prefs/settings_store.dart';
import '../../domain/models.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import 'desktop_title_bar.dart';

/// Windows 桌面主窗外壳：始终保持主窗页面树常驻挂载，不因最小化或切换独立灵动岛而卸载重建。
class DesktopHost extends ConsumerStatefulWidget {
  const DesktopHost({
    super.key,
    required this.child,
    required this.onOpenSession,
    this.onOpenSessionByIds,
  });

  final Widget child;
  final void Function(Session session) onOpenSession;
  final void Function(String machineId, String agent, String sessionId)?
      onOpenSessionByIds;

  @override
  ConsumerState<DesktopHost> createState() => _DesktopHostState();
}

class _DesktopHostState extends ConsumerState<DesktopHost> {
  StreamSubscription<int>? _closeSub;
  StreamSubscription<DesktopWindowMode>? _modeSub;
  StreamSubscription<DesktopNotificationActivation>? _notifyActivationSub;
  StreamSubscription<IslandOpenSessionRequest>? _islandOpenSessionSub;
  ProviderSubscription<bool>? _islandEnabledSub;
  bool _mainInBackground = false;
  Brightness? _lastSyncedBrightness;
  Color? _lastSyncedBg;
  bool? _lastSyncedReducedMotion;

  @override
  void initState() {
    super.initState();
    if (!isQingyaDesktop) return;
    _mainInBackground = QingyaWindowController.instance.isBackground;
    _modeSub = QingyaWindowController.instance.modeStream.listen((mode) {
      final nextBg = mode != DesktopWindowMode.normal;
      if (_mainInBackground == nextBg) return;
      _mainInBackground = nextBg;
      if (nextBg) {
        // 主窗退入后台/最小化时清理已解码图像缓存，并在释放离屏页后收缩进程工作集。
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _mainInBackground) {
            unawaited(QingyaWindowController.instance.trimMemory());
          }
        });
      }
      if (mounted) setState(() {});
    });
    _closeSub = QingyaWindowController.instance.closeRequested.listen((seq) {
      unawaited(_onClose(expectedShowSeq: seq));
    });
    DesktopNativeNotifier.instance.init();
    _notifyActivationSub = DesktopNativeNotifier.instance.activations.listen(
      _onNotificationActivated,
    );
    final islandCtrl = ref.read(islandControllerProvider.notifier);
    _islandOpenSessionSub =
        islandCtrl.openSessionRequests.listen(_onIslandOpenSession);
    TrayController.instance.setToggleIslandHandler(_onToggleIsland);
    unawaited(
      TrayController.instance.setIslandEnabled(
        ref.read(settingsProvider).islandEnabled,
      ),
    );
    _islandEnabledSub = ref.listenManual<bool>(
      settingsProvider.select((s) => s.islandEnabled),
      (_, next) => unawaited(TrayController.instance.setIslandEnabled(next)),
    );
    ref.read(desktopNotifierControllerProvider);
  }

  void _onToggleIsland() {
    if (!mounted) return;
    final current = ref.read(settingsProvider).islandEnabled;
    unawaited(
      ref.read(islandControllerProvider.notifier).setIslandEnabled(!current),
    );
  }

  void _onNotificationActivated(DesktopNotificationActivation activation) {
    if (activation.hasSession && widget.onOpenSessionByIds != null) {
      widget.onOpenSessionByIds!(
        activation.machineId!,
        activation.agent!,
        activation.sessionId!,
      );
      return;
    }
    unawaited(QingyaWindowController.instance.showMain());
  }

  void _onIslandOpenSession(IslandOpenSessionRequest req) {
    if (widget.onOpenSessionByIds != null) {
      widget.onOpenSessionByIds!(req.machineId, req.agent, req.sessionId);
      return;
    }
    unawaited(QingyaWindowController.instance.showMain());
  }

  Future<void> _onClose({int? expectedShowSeq}) async {
    await ref.read(islandControllerProvider.notifier).onMainCloseRequested(
          expectedShowSeq: expectedShowSeq,
          keepTaskbar: false,
        );
  }

  @override
  void dispose() {
    TrayController.instance.setToggleIslandHandler(null);
    _islandEnabledSub?.close();
    unawaited(_closeSub?.cancel() ?? Future.value());
    unawaited(_modeSub?.cancel() ?? Future.value());
    unawaited(_notifyActivationSub?.cancel() ?? Future.value());
    unawaited(_islandOpenSessionSub?.cancel() ?? Future.value());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!isQingyaDesktop) return widget.child;

    final brightness = Theme.of(context).brightness;
    final scaffoldColor = context.qingya.scaffold;
    if (_lastSyncedBrightness != brightness || _lastSyncedBg != scaffoldColor) {
      _lastSyncedBrightness = brightness;
      _lastSyncedBg = scaffoldColor;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(
          QingyaWindowController.instance.syncThemeBrightness(
            brightness,
            backgroundColor: scaffoldColor,
          ),
        );
      });
    }

    final reducedMotion = QingyaMotion.isReduced(context);
    if (_lastSyncedReducedMotion != reducedMotion) {
      _lastSyncedReducedMotion = reducedMotion;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ref.read(islandControllerProvider.notifier).setReducedMotion(
              reducedMotion,
            );
      });
    }

    return TickerMode(
      enabled: !_mainInBackground,
      child: ColoredBox(
        color: scaffoldColor,
        child: Column(
          children: [
            const DesktopTitleBar(),
            Expanded(child: widget.child),
          ],
        ),
      ),
    );
  }
}

Future<void> initDesktopShell({
  required void Function() onShowMain,
  required void Function() onQuit,
}) async {
  if (!isQingyaDesktop) return;
  await QingyaWindowController.instance.init();
  DesktopNativeNotifier.instance.init();
  await TrayController.instance.init(
    onShowMain: onShowMain,
    onQuit: onQuit,
  );
}
