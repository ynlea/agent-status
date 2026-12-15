import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'desktop_monitor.dart';
import 'desktop_platform.dart';
import 'window_controller.dart';

/// 系统托盘：显示主窗口 / 独立开关灵动岛 / 退出。Windows 必须使用 .ico。
class TrayController with TrayListener {
  TrayController._();

  static final TrayController instance = TrayController._();

  bool _ready = false;
  bool _islandEnabled = true;
  VoidCallback? onShowMain;
  VoidCallback? onToggleIsland;
  VoidCallback? onQuit;

  Future<void> init({
    required VoidCallback onShowMain,
    required VoidCallback onQuit,
    VoidCallback? onToggleIsland,
    bool islandEnabled = true,
  }) async {
    if (!isQingyaDesktop || _ready) return;
    this.onShowMain = onShowMain;
    this.onToggleIsland = onToggleIsland;
    this.onQuit = onQuit;
    _islandEnabled = islandEnabled;
    try {
      final iconPath = await _resolveIco();
      debugPrint('[TrayController] icon=$iconPath');
      await trayManager.setIcon(iconPath);
      try {
        await windowManager.setIcon(iconPath);
      } catch (e) {
        debugPrint('[TrayController] window setIcon: $e');
      }
      await trayManager.setToolTip('轻芽');
      await _rebuildContextMenu();
      trayManager.addListener(this);
      _ready = true;
    } catch (e, st) {
      debugPrint('[TrayController] init failed: $e\n$st');
    }
  }

  void setToggleIslandHandler(VoidCallback? handler) {
    onToggleIsland = handler;
  }

  /// 同步托盘菜单中「关闭灵动岛 / 开启灵动岛」文案，让用户随时可单独开关灵动岛。
  Future<void> setIslandEnabled(bool enabled) async {
    if (_islandEnabled == enabled) return;
    _islandEnabled = enabled;
    if (!_ready) return;
    try {
      await _rebuildContextMenu();
    } catch (e) {
      debugPrint('[TrayController] update menu failed: $e');
    }
  }

  Future<void> _rebuildContextMenu() {
    return trayManager.setContextMenu(
      Menu(
        items: [
          MenuItem(key: 'show', label: '显示轻芽'),
          MenuItem(
            key: 'toggle_island',
            label: _islandEnabled ? '关闭灵动岛' : '开启灵动岛',
          ),
          MenuItem.separator(),
          MenuItem(key: 'quit', label: '退出'),
        ],
      ),
    );
  }

  Future<String> _resolveIco() async {
    final exeDir = File(Platform.resolvedExecutable).parent;
    final sep = Platform.pathSeparator;
    final candidates = <String>[
      '${exeDir.path}${sep}data${sep}flutter_assets${sep}assets${sep}icons${sep}app_icon.ico',
      '${exeDir.path}${sep}app_icon.ico',
      '${Directory.current.path}${sep}windows${sep}runner${sep}resources${sep}app_icon.ico',
      '${Directory.current.path}${sep}assets${sep}icons${sep}app_icon.ico',
    ];
    for (final p in candidates) {
      if (await File(p).exists()) return p;
    }

    final data = await rootBundle.load('assets/icons/app_icon.ico');
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}${sep}qingya_tray.ico');
    await file.writeAsBytes(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      flush: true,
    );
    return file.path;
  }

  @override
  void onTrayIconMouseDown() {
    onShowMain?.call();
  }

  @override
  void onTrayIconRightMouseDown() {
    trayManager.popUpContextMenu();
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'show':
        onShowMain?.call();
      case 'toggle_island':
        onToggleIsland?.call();
      case 'quit':
        onQuit?.call();
    }
  }

  Future<void> dispose() async {
    if (!_ready) return;
    trayManager.removeListener(this);
    try {
      await trayManager.destroy();
    } catch (_) {}
    _ready = false;
  }

  Future<void> quit() async {
    await DesktopMonitorController.instance.stop();
    await dispose();
    await QingyaWindowController.instance.quitApp();
    exit(0);
  }
}
