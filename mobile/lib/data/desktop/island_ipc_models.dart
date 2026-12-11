import '../../domain/models.dart';
import '../../domain/sprout_growth.dart';
import 'island_models.dart';

/// 独立灵动岛子进程启动参数。
class IslandProcessLaunchArgs {
  const IslandProcessLaunchArgs({
    required this.port,
    required this.token,
  });

  final int port;
  final String token;

  bool get isValid => port > 0 && port <= 65535 && token.isNotEmpty;
}

/// 解析命令行参数：包含 `--island` 时返回独立灵动岛进程参数，否则返回 null。
IslandProcessLaunchArgs? parseIslandLaunchArgs(List<String> args) {
  var isIsland = false;
  var port = 0;
  var token = '';

  for (var i = 0; i < args.length; i++) {
    final arg = args[i].trim();
    if (arg == '--island') {
      isIsland = true;
    } else if (arg.startsWith('--island-port=')) {
      port = int.tryParse(arg.substring('--island-port='.length).trim()) ?? 0;
    } else if (arg == '--island-port' && i + 1 < args.length) {
      port = int.tryParse(args[++i].trim()) ?? 0;
    } else if (arg.startsWith('--island-token=')) {
      token = arg.substring('--island-token='.length).trim();
    } else if (arg == '--island-token' && i + 1 < args.length) {
      token = args[++i].trim();
    }
  }

  if (!isIsland) return null;
  return IslandProcessLaunchArgs(port: port, token: token);
}

/// 主进程推送给独立灵动岛子进程的完整展示快照。
class IslandRemoteSnapshot {
  const IslandRemoteSnapshot({
    this.enabled = false,
    this.visible = false,
    this.reducedMotion = false,
    this.connected = false,
    this.monitorDevice = '',
    this.resetPresentation = false,
    this.onlineMachines = 0,
    this.workingSessions = 0,
    this.todayTokens,
    this.todayCostUsd,
    this.todayEvents = 0,
    this.todayGrowthScore,
    this.sproutEnabled = true,
    this.sproutVariety,
    this.sproutPot = SproutPot.terracotta,
    this.announcementId,
    this.announcement,
    this.sessions = const [],
  });

  final bool enabled;
  final bool visible;
  final bool reducedMotion;
  final bool connected;
  final String monitorDevice;
  final bool resetPresentation;
  final int onlineMachines;
  final int workingSessions;
  final int? todayTokens;
  final double? todayCostUsd;
  final int todayEvents;
  final int? todayGrowthScore;
  final bool sproutEnabled;
  final SproutVariety? sproutVariety;
  final SproutPot sproutPot;
  final String? announcementId;
  final IslandAnnouncement? announcement;
  final List<Session> sessions;

  IslandRemoteSnapshot copyWith({
    bool? enabled,
    bool? visible,
    bool? reducedMotion,
    bool? connected,
    String? monitorDevice,
    bool? resetPresentation,
    int? onlineMachines,
    int? workingSessions,
    int? todayTokens,
    double? todayCostUsd,
    int? todayEvents,
    int? todayGrowthScore,
    bool? sproutEnabled,
    SproutVariety? sproutVariety,
    SproutPot? sproutPot,
    String? announcementId,
    IslandAnnouncement? announcement,
    List<Session>? sessions,
    bool clearAnnouncement = false,
  }) {
    return IslandRemoteSnapshot(
      enabled: enabled ?? this.enabled,
      visible: visible ?? this.visible,
      reducedMotion: reducedMotion ?? this.reducedMotion,
      connected: connected ?? this.connected,
      monitorDevice: monitorDevice ?? this.monitorDevice,
      resetPresentation: resetPresentation ?? this.resetPresentation,
      onlineMachines: onlineMachines ?? this.onlineMachines,
      workingSessions: workingSessions ?? this.workingSessions,
      todayTokens: todayTokens ?? this.todayTokens,
      todayCostUsd: todayCostUsd ?? this.todayCostUsd,
      todayEvents: todayEvents ?? this.todayEvents,
      todayGrowthScore: todayGrowthScore ?? this.todayGrowthScore,
      sproutEnabled: sproutEnabled ?? this.sproutEnabled,
      sproutVariety: sproutVariety ?? this.sproutVariety,
      sproutPot: sproutPot ?? this.sproutPot,
      announcementId:
          clearAnnouncement ? null : (announcementId ?? this.announcementId),
      announcement:
          clearAnnouncement ? null : (announcement ?? this.announcement),
      sessions: sessions ?? this.sessions,
    );
  }

  /// 将远端快照还原为 IslandSurface 可直接渲染的视图模型。
  IslandViewModel toViewModel({
    required IslandPhase phase,
    required bool pinned,
    IslandAnnouncement? announcementOverride,
    bool clearAnnouncement = false,
  }) {
    return IslandViewModel.fromSessions(
      sessions,
      phase: phase,
      pinned: pinned,
      enabled: enabled,
      announcement:
          clearAnnouncement ? null : (announcementOverride ?? announcement),
      connected: connected,
      onlineMachines: onlineMachines,
      workingSessions: workingSessions,
      todayTokens: todayTokens,
      todayCostUsd: todayCostUsd,
      todayEvents: todayEvents,
      todayGrowthScore: todayGrowthScore,
      sproutEnabled: sproutEnabled,
      sproutVariety: sproutVariety,
      sproutPot: sproutPot,
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'enabled': enabled,
      'visible': visible,
      'reducedMotion': reducedMotion,
      'connected': connected,
      'monitorDevice': monitorDevice,
      'resetPresentation': resetPresentation,
      'onlineMachines': onlineMachines,
      'workingSessions': workingSessions,
      if (todayTokens != null) 'todayTokens': todayTokens,
      if (todayCostUsd != null) 'todayCostUsd': todayCostUsd,
      'todayEvents': todayEvents,
      if (todayGrowthScore != null) 'todayGrowthScore': todayGrowthScore,
      'sproutEnabled': sproutEnabled,
      if (sproutVariety != null) 'sproutVariety': sproutVariety!.slug,
      'sproutPot': sproutPot.slug,
      if (announcementId != null && announcementId!.isNotEmpty)
        'announcementId': announcementId,
      if (announcement != null) 'announcement': announcement!.toJson(),
      'sessions': [
        for (final s in sessions) _sessionToJson(s),
      ],
    };
  }

  factory IslandRemoteSnapshot.fromJson(Map<String, dynamic> json) {
    final rawAnn = json['announcement'];
    final rawSessions = json['sessions'];
    final parsedSessions = <Session>[];
    if (rawSessions is List) {
      for (final entry in rawSessions) {
        if (entry is Map) {
          parsedSessions.add(
            Session.fromJson(entry.cast<String, dynamic>()),
          );
        }
      }
    }
    return IslandRemoteSnapshot(
      enabled: json['enabled'] == true,
      visible: json['visible'] == true,
      reducedMotion: json['reducedMotion'] == true,
      connected: json['connected'] == true,
      monitorDevice: '${json['monitorDevice'] ?? ''}',
      resetPresentation: json['resetPresentation'] == true,
      onlineMachines: _asInt(json['onlineMachines']) ?? 0,
      workingSessions: _asInt(json['workingSessions']) ?? 0,
      todayTokens: _asInt(json['todayTokens']),
      todayCostUsd: _asDouble(json['todayCostUsd']),
      todayEvents: _asInt(json['todayEvents']) ?? 0,
      todayGrowthScore: _asInt(json['todayGrowthScore']),
      sproutEnabled: json['sproutEnabled'] != false,
      sproutVariety: SproutVariety.fromSlug(json['sproutVariety']?.toString()),
      sproutPot: SproutPot.fromSlug(json['sproutPot']?.toString()),
      announcementId: json['announcementId']?.toString(),
      announcement: rawAnn is Map
          ? IslandAnnouncement.fromJson(rawAnn.cast<String, dynamic>())
          : null,
      sessions: parsedSessions,
    );
  }

  static Map<String, dynamic> _sessionToJson(Session s) {
    return <String, dynamic>{
      'machine_id': s.machineId,
      if (s.machineName != null) 'machine_name': s.machineName,
      'agent': s.agent,
      'session_id': s.sessionId,
      'display_name': s.displayName,
      'state': s.state.apiValue,
      'message': s.message,
      'confidence': s.confidence,
      'attention_reason': s.attentionReason,
      if (s.updatedAt != null) 'updated_at': s.updatedAt!.toIso8601String(),
      if (s.startedAt != null) 'started_at': s.startedAt!.toIso8601String(),
      if (s.realUsage != null) 'real_usage': s.realUsage,
      'cwd': s.cwd,
      'last_assistant_message': s.lastAssistantMessage,
      'parent_session_id': s.parentSessionId,
      'source': s.source,
    };
  }

  static int? _asInt(Object? raw) {
    if (raw == null) return null;
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    return int.tryParse(raw.toString());
  }

  static double? _asDouble(Object? raw) {
    if (raw == null) return null;
    if (raw is double) return raw;
    if (raw is num) return raw.toDouble();
    return double.tryParse(raw.toString());
  }
}

/// 独立灵动岛子进程发回主进程的交互事件类型。
enum IslandRemoteEventType {
  ready,
  openMain,
  openSession,
  announcementFinished,
}

/// 独立灵动岛子进程发回主进程的交互事件。
class IslandRemoteEvent {
  const IslandRemoteEvent({
    required this.type,
    this.machineId = '',
    this.agent = '',
    this.sessionId = '',
    this.dismissed = false,
  });

  final IslandRemoteEventType type;
  final String machineId;
  final String agent;
  final String sessionId;
  final bool dismissed;

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'type': type.name,
      if (machineId.isNotEmpty) 'machineId': machineId,
      if (agent.isNotEmpty) 'agent': agent,
      if (sessionId.isNotEmpty) 'sessionId': sessionId,
      if (type == IslandRemoteEventType.announcementFinished)
        'dismissed': dismissed,
    };
  }

  static IslandRemoteEvent? fromJson(Map<String, dynamic> json) {
    final rawType = '${json['type'] ?? ''}'.trim();
    final type = switch (rawType) {
      'ready' => IslandRemoteEventType.ready,
      'openMain' => IslandRemoteEventType.openMain,
      'openSession' => IslandRemoteEventType.openSession,
      'announcementFinished' => IslandRemoteEventType.announcementFinished,
      _ => null,
    };
    if (type == null) return null;
    return IslandRemoteEvent(
      type: type,
      machineId: '${json['machineId'] ?? ''}'.trim(),
      agent: '${json['agent'] ?? ''}'.trim(),
      sessionId: '${json['sessionId'] ?? ''}'.trim(),
      dismissed: json['dismissed'] == true,
    );
  }
}
