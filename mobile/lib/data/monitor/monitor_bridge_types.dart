/// 手机端点击系统通知后携带的目标会话标识。
class MobileNotificationTarget {
  const MobileNotificationTarget({
    required this.machineId,
    required this.agent,
    required this.sessionId,
  });

  final String machineId;
  final String agent;
  final String sessionId;

  bool get isValid =>
      machineId.isNotEmpty && agent.isNotEmpty && sessionId.isNotEmpty;

  static MobileNotificationTarget? fromMap(dynamic raw) {
    if (raw is! Map) return null;
    final machineId = '${raw['machineId'] ?? raw['machine_id'] ?? ''}'.trim();
    final agent = '${raw['agent'] ?? ''}'.trim();
    final sessionId = '${raw['sessionId'] ?? raw['session_id'] ?? ''}'.trim();
    if (machineId.isEmpty || agent.isEmpty || sessionId.isEmpty) {
      return null;
    }
    return MobileNotificationTarget(
      machineId: machineId,
      agent: agent,
      sessionId: sessionId,
    );
  }
}

/// 手机端原生通知动作的执行结果。
class MobileNotifyResult {
  const MobileNotifyResult({
    required this.ok,
    this.error,
  });

  const MobileNotifyResult.success()
      : ok = true,
        error = null;

  const MobileNotifyResult.failure(String message)
      : ok = false,
        error = message;

  final bool ok;
  final String? error;
}
