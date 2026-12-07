import 'dart:async';

import 'desktop_notification_models.dart';

/// Web / 非 IO 平台的桌面原生通知空实现。
class DesktopNativeNotifier {
  DesktopNativeNotifier._();

  static final DesktopNativeNotifier instance = DesktopNativeNotifier._();

  Stream<DesktopNotificationActivation> get activations =>
      const Stream.empty();

  void init() {}

  Future<DesktopNotifyResult> show(DesktopNotificationItem item) async {
    return const DesktopNotifyResult.failure('当前平台不支持系统原生通知');
  }

  Future<void> dispose() async {}
}
