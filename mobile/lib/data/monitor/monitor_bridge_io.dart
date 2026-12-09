import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../domain/models.dart';
import 'monitor_bridge_types.dart';

/// Bridges Flutter settings to the Android `:monitor` foreground service.
class MonitorBridge {
  MonitorBridge._();

  static const _channel = MethodChannel('qingya/monitor');

  @visibleForTesting
  static bool? debugOverrideAndroid;

  // Use dart:io Platform so widget tests on Linux/macOS skip the channel
  // (defaultTargetPlatform is often android in tests).
  static bool get _android =>
      debugOverrideAndroid ?? (!kIsWeb && Platform.isAndroid);

  static bool get isSupported => _android;

  static String? lastError;
  static String lastStatus = '未同步';
  static bool? notificationPermissionGranted;
  static bool? ignoringBatteryOptimizations;

  static bool _tapListenerBound = false;
  static final StreamController<MobileNotificationTarget> _notificationTaps =
      StreamController<MobileNotificationTarget>.broadcast();

  static Stream<MobileNotificationTarget> get notificationTaps =>
      _notificationTaps.stream;

  @visibleForTesting
  static void resetForTest() {
    debugOverrideAndroid = null;
    lastError = null;
    lastStatus = '未同步';
    notificationPermissionGranted = null;
    ignoringBatteryOptimizations = null;
    _tapListenerBound = false;
  }

  @visibleForTesting
  static void emitNotificationTapForTest(MobileNotificationTarget target) {
    if (target.isValid) {
      _notificationTaps.add(target);
    }
  }

  /// 注册原生通知点击回传监听，并取出冷启动时暂存的目标会话。
  static Future<MobileNotificationTarget?> initNotificationTapListener() async {
    if (!_android) return null;
    if (!_tapListenerBound) {
      _tapListenerBound = true;
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'openNotificationSession') {
          final target = MobileNotificationTarget.fromMap(call.arguments);
          if (target != null) {
            _notificationTaps.add(target);
          }
        }
      });
    }
    try {
      final raw =
          await _channel.invokeMethod<dynamic>('consumePendingNotification');
      return MobileNotificationTarget.fromMap(raw);
    } catch (e) {
      debugPrint('[MonitorBridge] consumePendingNotification failed: $e');
      return null;
    }
  }

  static Future<void> apply(AppSettings settings) async {
    if (!_android) {
      lastStatus = '非 Android';
      return;
    }
    try {
      // 演示模式或桌面本地模式下暂停移动端后台服务，但保留已保存的在线凭据。
      if (settings.demoMode || settings.isLocalMode) {
        await _channel.invokeMethod('stop');
        lastError = null;
        lastStatus =
            settings.demoMode ? '演示模式（后台已暂停）' : '本地模式（仅桌面端支持）';
        debugPrint('[MonitorBridge] stop for ${settings.demoMode ? 'demo' : 'local'}');
        return;
      }
      final url = settings.baseUrl.trim();
      final key = settings.apiKey.trim();
      final result = await _channel.invokeMethod<dynamic>(
        'syncAndStart',
        <String, dynamic>{
          'serverUrl': url,
          'apiKey': key,
          'notifyEnabled': settings.notifyEnabled,
          'notifyConfirm': settings.notifyConfirm,
          'notifyWorking': settings.notifyWorking,
          'notifyDone': settings.notifyDone,
          'notifyConfirmLevel': settings.notifyConfirmLevel.storageValue,
          'notifyWorkingLevel': settings.notifyWorkingLevel.storageValue,
          'notifyDoneLevel': settings.notifyDoneLevel.storageValue,
          'notifyMutedMachines': settings.notifyMutedMachines,
          'notifyMutedAgents': settings.notifyMutedAgents,
          'notifyMuteInForeground': settings.notifyMuteInForeground,
          'notifyDndEnabled': settings.notifyDndEnabled,
          'notifyDndStartMinute': settings.notifyDndStartMinute,
          'notifyDndEndMinute': settings.notifyDndEndMinute,
          'notifyDndAllowConfirm': settings.notifyDndAllowConfirm,
        },
      );
      lastError = null;
      final map = result is Map ? result.cast<dynamic, dynamic>() : const {};
      final started = map['started'] == true;
      final perm = map['notificationPermission'];
      if (perm is bool) {
        notificationPermissionGranted = perm;
      }
      final battery = map['ignoringBatteryOptimizations'];
      if (battery is bool) {
        ignoringBatteryOptimizations = battery;
      }
      if (url.isEmpty || key.isEmpty) {
        lastStatus = '未配置服务';
      } else if (started) {
        lastStatus = perm == false ? '已启动（请允许通知权限）' : '后台监测已启动';
      } else {
        lastStatus = '未启动';
      }
      debugPrint('[MonitorBridge] apply => $lastStatus raw=$result');
    } catch (e, st) {
      lastError = '$e';
      lastStatus = '启动失败';
      debugPrint('[MonitorBridge] apply failed: $e\n$st');
    }
  }

  static Future<Map<String, dynamic>> status() async {
    if (!_android) return {'configured': false};
    try {
      final result = await _channel.invokeMethod<dynamic>('status');
      if (result is Map) {
        final map = result.map((k, v) => MapEntry('$k', v));
        if (map['notificationPermission'] is bool) {
          notificationPermissionGranted = map['notificationPermission'] as bool;
        }
        if (map['ignoringBatteryOptimizations'] is bool) {
          ignoringBatteryOptimizations =
              map['ignoringBatteryOptimizations'] as bool;
        }
        return map;
      }
    } catch (e) {
      lastError = '$e';
    }
    return {'configured': false, 'error': lastError};
  }

  static Future<MobileNotifyResult> sendTestNotification() async {
    if (!_android) {
      return const MobileNotifyResult.failure('当前平台不支持手机测试通知');
    }
    try {
      final result =
          await _channel.invokeMethod<dynamic>('sendTestNotification');
      if (result is Map) {
        final ok = result['ok'] == true;
        final err = result['error']?.toString();
        return ok
            ? const MobileNotifyResult.success()
            : MobileNotifyResult.failure(err ?? '发送失败');
      }
      return const MobileNotifyResult.success();
    } catch (e) {
      return MobileNotifyResult.failure('$e');
    }
  }

  static Future<bool> openNotificationSettings() async {
    if (!_android) return false;
    try {
      return await _channel.invokeMethod<bool>('openNotificationSettings') ==
          true;
    } catch (e) {
      debugPrint('[MonitorBridge] openNotificationSettings failed: $e');
      return false;
    }
  }

  static Future<bool> openBatteryOptimizationSettings() async {
    if (!_android) return false;
    try {
      return await _channel
              .invokeMethod<bool>('openBatteryOptimizationSettings') ==
          true;
    } catch (e) {
      debugPrint('[MonitorBridge] openBatteryOptimizationSettings failed: $e');
      return false;
    }
  }

  static Future<void> stop() async {
    if (!_android) return;
    try {
      await _channel.invokeMethod<void>('stop');
      lastStatus = '已停止';
    } catch (e) {
      lastError = '$e';
      debugPrint('[MonitorBridge] stop failed: $e');
    }
  }
}
