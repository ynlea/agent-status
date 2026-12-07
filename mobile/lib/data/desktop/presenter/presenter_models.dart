import '../../../domain/models.dart';
import '../../repo/status_repository.dart';
import '../island_models.dart';

/// 桌面展示插件统一消费的实时状态快照（单向只读，不含完整对话记录）。
class DesktopPresentationSnapshot {
  const DesktopPresentationSnapshot({
    this.connected = false,
    this.filteredSessions = const [],
    this.primarySession,
    this.onlineMachines = 0,
    this.workingSessions = 0,
    this.confirmSessions = 0,
    this.doneSessions = 0,
    this.todayTokens,
    this.todayCostUsd,
    this.mainWindowInForeground = true,
    this.presenterMode = DesktopPresenterMode.island,
  });

  final bool connected;
  final List<Session> filteredSessions;
  final Session? primarySession;
  final int onlineMachines;
  final int workingSessions;
  final int confirmSessions;
  final int doneSessions;
  final int? todayTokens;
  final double? todayCostUsd;
  final bool mainWindowInForeground;
  final DesktopPresenterMode presenterMode;

  /// 与灵动岛悬停胶囊、手机端常驻通知保持一致的摘要行。
  String get liveSummaryLine {
    final usage = IslandViewModel.formatLiveTokens(todayTokens);
    return '$onlineMachines 台在线 · $workingSessions 个进行中任务 · $usage';
  }

  /// 判断会话是否允许出现在桌面展示列表与持续状态联动中。
  static bool allowInDesktopList(AppSettings settings, Session s) {
    if (!settings.rawLevelFor(s.state).isEnabled) return false;
    final mid = s.machineId.trim();
    if (mid.isNotEmpty && settings.notifyMutedMachines.contains(mid)) {
      return false;
    }
    final ag = s.agent.trim().toLowerCase();
    if (ag.isNotEmpty &&
        settings.notifyMutedAgents.any((e) => e.trim().toLowerCase() == ag)) {
      return false;
    }
    return true;
  }

  /// 判断会话变更是否允许触发强提醒播报（复用总开关、分级、屏蔽列表与免打扰）。
  static bool allowDesktopAnnouncement(
    AppSettings settings,
    Session s, {
    DateTime? now,
  }) {
    final level = settings.effectiveNotificationLevel(
      state: s.state,
      machineId: s.machineId,
      agent: s.agent,
      now: now,
    );
    return level == NotificationLevel.alert;
  }

  /// 从状态仓快照与设置构造展示插件统一快照。
  static DesktopPresentationSnapshot build({
    required StatusSnapshot status,
    required AppSettings settings,
    required bool mainWindowInForeground,
    int? todayTokens,
    double? todayCostUsd,
  }) {
    final filtered = IslandViewModel.filterSessions(
      activeSessions: status.activeSessions,
      notifyConfirm: settings.notifyConfirm,
      notifyWorking: settings.notifyWorking,
      notifyDone: settings.notifyDone,
      allowSession: (s) => allowInDesktopList(settings, s),
    );
    final online = status.machines.where((m) => m.online).length;
    // 只统计 root 会话，避免 Codex subagent 抬高进行中任务计数。
    final workingRoot = status.sessions
        .where((s) => s.isRoot && s.state == SessionState.working)
        .length;
    final confirmCount =
        filtered.where((s) => s.state == SessionState.confirm).length;
    final doneCount =
        filtered.where((s) => s.state == SessionState.done).length;
    final tokens = todayTokens ??
        status.sessions.fold<int>(
          0,
          (sum, s) => sum + (s.realUsage ?? 0),
        );
    return DesktopPresentationSnapshot(
      connected: status.connected,
      filteredSessions: filtered,
      primarySession: filtered.isEmpty ? null : filtered.first,
      onlineMachines: online,
      workingSessions: workingRoot,
      confirmSessions: confirmCount,
      doneSessions: doneCount,
      todayTokens: tokens,
      todayCostUsd: todayCostUsd,
      mainWindowInForeground: mainWindowInForeground,
      presenterMode: settings.desktopPresenterMode,
    );
  }

  /// 生成用于防抖去重的状态签名，忽略无关字段抖动。
  String get dedupSignature {
    final p = primarySession;
    final pKey = p == null ? '' : IslandViewModel.sessionKey(p);
    final pState = p?.state.name ?? 'idle';
    final pMsg = p?.message.trim() ?? '';
    return '$connected|$onlineMachines|$workingSessions|$confirmSessions|'
        '$doneSessions|$pKey|$pState|$pMsg';
  }

  Map<String, dynamic> toSummaryJson() => {
        'connected': connected,
        'online_machines': onlineMachines,
        'working_sessions': workingSessions,
        'confirm_sessions': confirmSessions,
        'done_sessions': doneSessions,
        'today_tokens': todayTokens,
        'today_cost_usd': todayCostUsd,
        'live_summary_line': liveSummaryLine,
      };

  Map<String, dynamic>? primaryToJson() {
    final p = primarySession;
    if (p == null) return null;
    final ann = IslandAnnouncement.fromSession(p);
    return {
      'session_key': ann.sessionKey,
      'state': p.state.name,
      'machine_name': ann.machineName,
      'agent': p.agent,
      'agent_label': ann.agentLabel,
      'project': ann.projectLabel,
      'prompt': ann.prompt,
    };
  }
}

/// 桌面展示插件强提醒播报事件。
class DesktopAnnouncementEvent {
  DesktopAnnouncementEvent({
    required this.announcement,
    DateTime? occurredAt,
  }) : occurredAt = (occurredAt ?? DateTime.now()).toUtc();

  final IslandAnnouncement announcement;
  final DateTime occurredAt;

  String get sessionKey => announcement.sessionKey;
  SessionState get state => announcement.state;

  Map<String, dynamic> toJson() => {
        'session_key': announcement.sessionKey,
        'state': announcement.state.name,
        'machine_name': announcement.machineName,
        'agent_label': announcement.agentLabel,
        'project_label': announcement.projectLabel,
        'prompt': announcement.prompt,
        'line': announcement.line,
      };
}

/// 桌面展示/通知扩展口：灵动岛、桌宠与本地推送均实现此契约。
abstract class DesktopPresenterSink {
  String get id;

  Future<void> onActivate();
  Future<void> onDeactivate();
  Future<void> onSnapshot(DesktopPresentationSnapshot snapshot);
  Future<void> onAnnouncement(DesktopAnnouncementEvent event);
  Future<void> dispose();
}
