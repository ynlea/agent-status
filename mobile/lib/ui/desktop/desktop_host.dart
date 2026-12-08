import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/desktop/desktop_notification_models.dart';
import '../../data/desktop/desktop_notifier.dart';
import '../../data/desktop/desktop_notifier_controller.dart';
import '../../data/desktop/desktop_platform.dart';
import '../../data/desktop/island_controller.dart';
import '../../data/desktop/island_models.dart';
import '../../data/desktop/tray_controller.dart';
import '../../data/desktop/window_controller.dart';
import '../../domain/models.dart';
import '../../theme/qingya_theme.dart';
import 'desktop_title_bar.dart';
import 'island_bar.dart';

/// 主窗打开：只有标题栏 + 内容，不画灵动岛。
/// 主窗隐藏：整窗变形为屏顶岛。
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
  DesktopWindowMode _mode = DesktopWindowMode.normal;
  Brightness? _lastSyncedBrightness;

  @override
  void initState() {
    super.initState();
    if (!isQingyaDesktop) return;
    _mode = QingyaWindowController.instance.mode;
    _closeSub = QingyaWindowController.instance.closeRequested.listen((seq) {
      unawaited(_onClose(expectedShowSeq: seq));
    });
    _modeSub = QingyaWindowController.instance.modeStream.listen((m) {
      if (mounted) setState(() => _mode = m);
    });
    DesktopNativeNotifier.instance.init();
    _notifyActivationSub = DesktopNativeNotifier.instance.activations.listen(
      _onNotificationActivated,
    );
    ref.read(islandControllerProvider);
    ref.read(desktopNotifierControllerProvider);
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

  Future<void> _onClose({int? expectedShowSeq}) async {
    final keepTaskbar =
        QingyaWindowController.instance.takePendingKeepTaskbar();
    await ref.read(islandControllerProvider.notifier).onMainCloseRequested(
          expectedShowSeq: expectedShowSeq,
          keepTaskbar: keepTaskbar,
        );
  }

  @override
  void dispose() {
    unawaited(_closeSub?.cancel() ?? Future.value());
    unawaited(_modeSub?.cancel() ?? Future.value());
    unawaited(_notifyActivationSub?.cancel() ?? Future.value());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!isQingyaDesktop) return widget.child;

    // 仅在深浅主题实际变化时同步 Windows 主窗底色，避免每次重建都走原生通道。
    final brightness = Theme.of(context).brightness;
    if (_lastSyncedBrightness != brightness) {
      _lastSyncedBrightness = brightness;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(
          QingyaWindowController.instance.syncThemeBrightness(brightness),
        );
      });
    }

    // 仅主窗隐藏（岛形态）时订阅并绘制灵动岛，主窗日常浏览滚动时不受岛状态更新牵连重建。
    if (_mode == DesktopWindowMode.island) {
      return _StandaloneIslandHost(onOpenSession: widget.onOpenSession);
    }

    // 主窗打开：不展示灵动岛
    return ColoredBox(
      color: context.qingya.scaffold,
      child: Column(
        children: [
          const DesktopTitleBar(),
          Expanded(child: widget.child),
        ],
      ),
    );
  }
}

class _StandaloneIslandHost extends ConsumerWidget {
  const _StandaloneIslandHost({required this.onOpenSession});

  final void Function(Session session) onOpenSession;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final island = ref.watch(islandControllerProvider);
    final ctrl = ref.read(islandControllerProvider.notifier);

    // DesktopHost 位于 MaterialApp.builder 内（Navigator/Overlay 之上），
    // 必须为独立岛宿主提供局部 Overlay，防止 Tooltip 等依赖 Overlay 的组件在 Release 下渲染灰块。
    return Material(
      color: const Color(0x00000000),
      child: _IslandOverlayHost(
        child: Align(
          alignment: Alignment.topCenter,
          child: Padding(
            padding: EdgeInsets.only(
              top: island.phase == IslandPhase.strip ? 3 : 4,
            ),
            child: IslandSurface(
              viewModel: island,
              standalone: true,
              onOpenSession: onOpenSession,
              onOpenMain: () =>
                  unawaited(QingyaWindowController.instance.showMain()),
              onHoverEnter: ctrl.onHoverEnter,
              onHoverExit: ctrl.onHoverExit,
              onTap: ctrl.onTap,
              onCollapse: ctrl.collapse,
              onAnnouncementFinished: ctrl.onAnnouncementFinished,
            ),
          ),
        ),
      ),
    );
  }
}

class _IslandOverlayHost extends StatefulWidget {
  const _IslandOverlayHost({required this.child});

  final Widget child;

  @override
  State<_IslandOverlayHost> createState() => _IslandOverlayHostState();
}

class _IslandOverlayHostState extends State<_IslandOverlayHost> {
  late final OverlayEntry _entry;

  @override
  void initState() {
    super.initState();
    _entry = OverlayEntry(builder: (_) => widget.child);
  }

  @override
  void didUpdateWidget(covariant _IslandOverlayHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.child != widget.child) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _entry.markNeedsBuild();
      });
    }
  }

  @override
  void dispose() {
    _entry.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Overlay(initialEntries: [_entry]);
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
