import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models.dart';
import '../prefs/active_connection.dart';
import '../prefs/settings_store.dart';
import '../repo/status_repository.dart';
import 'desktop_notification_models.dart';
import 'desktop_notifier.dart';
import 'desktop_platform.dart';
import 'window_controller.dart';

typedef DesktopNotificationSender = Future<DesktopNotifyResult> Function(
  DesktopNotificationItem item,
);

/// 桌面端系统原生通知调度器：
/// - 仅在 `desktopNotifyChannel == DesktopNotifyChannel.native` 时发送系统通知；
/// - 与顶栏灵动岛常驻独立，二者并存时只由系统通知负责弹窗/静默入通知中心；
/// - 冷启动与切换通道时先记基线，避免把已有会话一口气补发成多条通知。
class DesktopNotifierController {
  DesktopNotifierController(
    this._ref, {
    bool? isDesktop,
    bool Function()? isMainWindowForeground,
    DesktopNotificationSender? sendNotification,
    DateTime Function()? now,
  })  : _isDesktop = isDesktop ?? isQingyaDesktop,
        _isMainWindowForeground = isMainWindowForeground ??
            (() => QingyaWindowController.instance.isMainWindowForeground),
        _sendNotification =
            sendNotification ?? DesktopNativeNotifier.instance.show,
        _now = now ?? DateTime.now {
    if (!_isDesktop) return;

    final initialSettings = _ref.read(settingsProvider);
    final initialSnap = _ref.read(statusRepositoryProvider);
    _lastChannel = initialSettings.desktopNotifyChannel;
    _lastNotifyEnabled = initialSettings.notifyEnabled;
    _seedBaselineFrom(initialSnap);

    _ref.listen<ActiveConnection>(activeConnectionProvider, (prev, next) {
      if (_disposed) return;
      if (prev?.endpointKey != next.endpointKey) {
        // 切换模式或连接端点时重置通知基线，防止将新环境的存量会话误报为状态变更。
        _hasBaseline = false;
        _lastSessions = const [];
      }
    });

    _ref.listen<AppSettings>(settingsProvider, (_, next) {
      if (_disposed) return;
      final channelChanged = _lastChannel != next.desktopNotifyChannel;
      final reEnabled = !_lastNotifyEnabled && next.notifyEnabled;
      _lastChannel = next.desktopNotifyChannel;
      _lastNotifyEnabled = next.notifyEnabled;
      if (channelChanged || reEnabled) {
        _seedBaselineFrom(_ref.read(statusRepositoryProvider));
      }
    });

    _ref.listen<StatusSnapshot>(statusRepositoryProvider, (_, next) {
      if (_disposed) return;
      _onStatusSnapshot(next);
    });
  }

  final Ref _ref;
  final bool _isDesktop;
  final bool Function() _isMainWindowForeground;
  final DesktopNotificationSender _sendNotification;
  final DateTime Function() _now;

  bool _disposed = false;
  bool _hasBaseline = false;
  List<Session> _lastSessions = const [];
  DesktopNotifyChannel _lastChannel = DesktopNotifyChannel.island;
  bool _lastNotifyEnabled = true;

  List<Session> _enrichSessions(StatusSnapshot snapshot) {
    if (snapshot.sessions.isEmpty) return const [];
    final machineNames = <String, String>{
      for (final m in snapshot.machines)
        if (m.machineName.trim().isNotEmpty) m.machineId: m.machineName,
    };
    return [
      for (final s in snapshot.sessions)
        if (s.isRoot)
          s.copyWith(
            machineName: (s.machineName ?? '').trim().isNotEmpty
                ? s.machineName
                : machineNames[s.machineId],
          ),
    ];
  }

  void _seedBaselineFrom(StatusSnapshot snapshot) {
    final enriched = _enrichSessions(snapshot);
    _lastSessions = enriched;
    _hasBaseline = snapshot.connected || enriched.isNotEmpty;
  }

  void _onStatusSnapshot(StatusSnapshot snapshot) {
    final enriched = _enrichSessions(snapshot);
    if (!_hasBaseline) {
      if (snapshot.connected || enriched.isNotEmpty) {
        _lastSessions = enriched;
        _hasBaseline = true;
      }
      return;
    }

    final previous = _lastSessions;
    _lastSessions = enriched;

    final settings = _ref.read(settingsProvider);
    final items = DesktopNotificationPlanner.diffNotifications(
      previous: previous,
      next: enriched,
      settings: settings,
      isMainWindowForeground: _isMainWindowForeground(),
      now: _now(),
    );
    if (items.isEmpty) return;

    for (final item in items) {
      unawaited(_sendNotification(item));
    }
  }

  Future<DesktopNotifyResult> sendTestNotification() {
    if (!_isDesktop) {
      return Future.value(
        const DesktopNotifyResult.failure('当前平台不支持系统原生通知'),
      );
    }
    return _sendNotification(
      DesktopNotificationPlanner.buildTestNotification(),
    );
  }

  void dispose() {
    _disposed = true;
  }
}

final desktopNotifierControllerProvider =
    Provider<DesktopNotifierController>((ref) {
  final controller = DesktopNotifierController(ref);
  ref.onDispose(controller.dispose);
  return controller;
});
