import 'package:flutter/foundation.dart';

/// Web / 非 IO 平台的托盘控制器空实现。
class TrayController {
  TrayController._();

  static final TrayController instance = TrayController._();

  VoidCallback? onShowMain;
  VoidCallback? onQuit;

  Future<void> init({
    required VoidCallback onShowMain,
    required VoidCallback onQuit,
  }) async {}

  Future<void> dispose() async {}

  Future<void> quit() async {}
}
