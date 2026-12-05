import 'dart:async';

import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';

import '../../data/desktop/desktop_platform.dart';
import '../../data/desktop/window_controller.dart';
import '../../theme/qingya_theme.dart';

/// 极简无重复自定义标题栏：仅保留无边框拖拽区与右侧系统窗口按钮，不再与侧边栏重复展示品牌名。
class DesktopTitleBar extends StatefulWidget {
  const DesktopTitleBar({super.key});

  static const double height = 32;

  @override
  State<DesktopTitleBar> createState() => _DesktopTitleBarState();
}

class _DesktopTitleBarState extends State<DesktopTitleBar> with WindowListener {
  bool _maximized = false;

  @override
  void initState() {
    super.initState();
    if (isQingyaDesktop) {
      windowManager.addListener(this);
      unawaited(_syncMax());
    }
  }

  @override
  void dispose() {
    if (isQingyaDesktop) {
      windowManager.removeListener(this);
    }
    super.dispose();
  }

  Future<void> _syncMax() async {
    try {
      final m = await windowManager.isMaximized();
      if (mounted) setState(() => _maximized = m);
    } catch (_) {}
  }

  @override
  void onWindowMaximize() => _syncMax();

  @override
  void onWindowUnmaximize() => _syncMax();

  @override
  void onWindowRestore() => _syncMax();

  @override
  Widget build(BuildContext context) {
    if (!isQingyaDesktop) return const SizedBox.shrink();
    final c = context.qingya;

    return Material(
      color: c.scaffold,
      elevation: 0,
      child: Container(
        height: DesktopTitleBar.height,
        decoration: BoxDecoration(
          color: c.scaffold,
          border: Border(bottom: BorderSide(color: c.hairline)),
        ),
        child: Row(
          children: [
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onPanStart: (_) {
                  unawaited(windowManager.startDragging());
                },
                onDoubleTap: () async {
                  try {
                    if (await windowManager.isMaximized()) {
                      await windowManager.unmaximize();
                    } else {
                      await windowManager.maximize();
                    }
                  } catch (_) {}
                },
                child: const SizedBox.expand(),
              ),
            ),
            _CaptionButton(
              icon: Icons.remove_rounded,
              onTap: () =>
                  QingyaWindowController.instance.requestHideToBackground(),
            ),
            _CaptionButton(
              icon: _maximized
                  ? Icons.fullscreen_exit_rounded
                  : Icons.crop_square_rounded,
              onTap: () async {
                try {
                  if (await windowManager.isMaximized()) {
                    await windowManager.unmaximize();
                  } else {
                    await windowManager.maximize();
                  }
                } catch (_) {}
              },
            ),
            _CaptionButton(
              icon: Icons.close_rounded,
              isClose: true,
              onTap: () => unawaited(windowManager.close()),
            ),
          ],
        ),
      ),
    );
  }
}

class _CaptionButton extends StatefulWidget {
  const _CaptionButton({
    required this.icon,
    required this.onTap,
    this.isClose = false,
  });

  final IconData icon;
  final VoidCallback onTap;
  final bool isClose;

  @override
  State<_CaptionButton> createState() => _CaptionButtonState();
}

class _CaptionButtonState extends State<_CaptionButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final Color bg;
    final Color fg;
    if (_hover) {
      bg = widget.isClose ? c.confirm : c.surfaceHover;
      fg = widget.isClose ? Colors.white : c.textPrimary;
    } else {
      bg = Colors.transparent;
      fg = c.textTertiary;
    }

    return MouseRegion(
      cursor: SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          width: 44,
          height: DesktopTitleBar.height,
          color: bg,
          alignment: Alignment.center,
          child: Icon(widget.icon, size: 15, color: fg),
        ),
      ),
    );
  }
}
