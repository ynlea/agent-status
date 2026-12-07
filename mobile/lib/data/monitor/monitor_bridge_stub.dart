import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../domain/models.dart';
import 'monitor_bridge_types.dart';

/// Web / 非 IO 平台的后台监测桥接空实现。
class MonitorBridge {
  MonitorBridge._();

  @visibleForTesting
  static bool? debugOverrideAndroid;

  static bool get isSupported => debugOverrideAndroid ?? false;

  static String? lastError;
  static String lastStatus = '网页预览模式';
  static bool? notificationPermissionGranted;
  static bool? ignoringBatteryOptimizations;

  static final StreamController<MobileNotificationTarget> _notificationTaps =
      StreamController<MobileNotificationTarget>.broadcast();

  static Stream<MobileNotificationTarget> get notificationTaps =>
      _notificationTaps.stream;

  @visibleForTesting
  static void resetForTest() {
    debugOverrideAndroid = null;
    lastError = null;
    lastStatus = '网页预览模式';
    notificationPermissionGranted = null;
    ignoringBatteryOptimizations = null;
  }

  @visibleForTesting
  static void emitNotificationTapForTest(MobileNotificationTarget target) {
    if (target.isValid) {
      _notificationTaps.add(target);
    }
  }

  static Future<MobileNotificationTarget?> initNotificationTapListener() async =>
      null;

  static Future<void> apply(AppSettings settings) async {
    lastStatus = '网页预览模式';
  }

  static Future<Map<String, dynamic>> status() async => {'configured': false};

  static Future<MobileNotifyResult> sendTestNotification() async =>
      const MobileNotifyResult.failure('当前平台不支持手机测试通知');

  static Future<bool> openNotificationSettings() async => false;

  static Future<bool> openBatteryOptimizationSettings() async => false;

  static Future<void> stop() async {}
}
