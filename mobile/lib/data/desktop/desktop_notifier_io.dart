import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'desktop_notification_models.dart';
import 'desktop_platform.dart';

/// Windows 桌面原生通知通道（对接原生 Runner `qingya/notifications`）。
class DesktopNativeNotifier {
  DesktopNativeNotifier._();

  static final DesktopNativeNotifier instance = DesktopNativeNotifier._();

  static const MethodChannel _channel = MethodChannel('qingya/notifications');

  final StreamController<DesktopNotificationActivation> _activations =
      StreamController<DesktopNotificationActivation>.broadcast();

  bool _initialized = false;

  Stream<DesktopNotificationActivation> get activations => _activations.stream;

  void init() {
    if (!isQingyaDesktop || _initialized) return;
    _initialized = true;
    _channel.setMethodCallHandler(_handleNativeCall);
  }

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    if (call.method != 'onNotificationActivated') return null;
    final raw = call.arguments;
    String payload = '';
    if (raw is Map) {
      payload = '${raw['payload'] ?? ''}';
    } else if (raw is String) {
      payload = raw;
    }
    if (!_activations.isClosed) {
      _activations.add(DesktopNotificationActivation.parse(payload));
    }
    return true;
  }

  Future<DesktopNotifyResult> show(DesktopNotificationItem item) async {
    if (!isQingyaDesktop) {
      return const DesktopNotifyResult.failure('当前平台不支持系统原生通知');
    }
    init();
    try {
      final ok = await _channel.invokeMethod<bool>(
        'showNotification',
        item.toChannelArgs(),
      );
      if (ok == true) {
        return const DesktopNotifyResult.success();
      }
      return const DesktopNotifyResult.failure('系统未能展示通知');
    } on PlatformException catch (e) {
      final detail = (e.message ?? e.code).trim();
      debugPrint('[DesktopNotifier] show failed: $detail');
      return DesktopNotifyResult.failure(
        detail.isEmpty ? '发送系统通知失败' : detail,
      );
    } catch (e) {
      debugPrint('[DesktopNotifier] show error: $e');
      return DesktopNotifyResult.failure('发送系统通知异常：$e');
    }
  }

  Future<void> dispose() async {
    if (_initialized) {
      _channel.setMethodCallHandler(null);
      _initialized = false;
    }
    await _activations.close();
  }
}
