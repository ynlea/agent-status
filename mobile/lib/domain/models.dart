import 'dart:convert';

import 'mcp_models.dart';

enum SessionState { confirm, working, done, idle }

SessionState sessionStateFrom(String? raw) {
  switch ((raw ?? '').toLowerCase()) {
    case 'confirm':
      return SessionState.confirm;
    case 'working':
      return SessionState.working;
    case 'done':
      return SessionState.done;
    default:
      return SessionState.idle;
  }
}

extension SessionStateX on SessionState {
  String get apiValue => name;

  String get labelZh {
    switch (this) {
      case SessionState.confirm:
        return '需确认';
      case SessionState.working:
        return '工作中';
      case SessionState.done:
        return '已完成';
      case SessionState.idle:
        return '空闲';
    }
  }

  int get sortRank {
    switch (this) {
      case SessionState.confirm:
        return 0;
      case SessionState.working:
        return 1;
      case SessionState.done:
        return 2;
      case SessionState.idle:
        return 3;
    }
  }

  bool get isActive => this != SessionState.idle;
}

class Machine {
  const Machine({
    required this.machineId,
    required this.machineName,
    required this.platform,
    required this.online,
    this.nameLocked = false,
    this.lastSeenAt,
    this.version = '',
    this.arch = '',
    this.binarySha256 = '',
    this.mcpGateway,
  });

  final String machineId;
  final String machineName;
  final String platform;
  final bool online;
  final bool nameLocked;
  final DateTime? lastSeenAt;
  /// 监测端二进制版本（如 v2.0.0），服务端从上报里带回
  final String version;
  /// 监测端运行架构（如 amd64 / arm64）
  final String arch;
  /// 监测端当前运行二进制文件的 SHA256（小写 64 位十六进制）
  final String binarySha256;
  /// 本机 MCP 网关运行态轻量摘要（用于设备卡状态展示与升级排空提醒）
  final MCPMachineSummary? mcpGateway;

  factory Machine.fromJson(Map<String, dynamic> json) {
    final rawMcp = json['mcp_gateway'];
    return Machine(
      machineId: '${json['machine_id'] ?? ''}',
      machineName: '${json['machine_name'] ?? json['machine_id'] ?? ''}',
      platform: '${json['platform'] ?? ''}',
      online: json['online'] == true,
      nameLocked: json['name_locked'] == true,
      lastSeenAt: _parseTime(json['last_seen_at_ms'] ?? json['last_seen_at']),
      version: '${json['version'] ?? ''}'.trim(),
      arch: '${json['arch'] ?? ''}'.trim().toLowerCase(),
      binarySha256: '${json['binary_sha256'] ?? ''}'.trim().toLowerCase(),
      mcpGateway: rawMcp is Map
          ? MCPMachineSummary.fromJson(rawMcp.cast<String, dynamic>())
          : null,
    );
  }

  Machine copyWith({
    bool? online,
    bool? nameLocked,
    String? version,
    String? arch,
    String? binarySha256,
    String? machineName,
    MCPMachineSummary? mcpGateway,
    bool clearMcpGateway = false,
  }) =>
      Machine(
        machineId: machineId,
        machineName: machineName ?? this.machineName,
        platform: platform,
        online: online ?? this.online,
        nameLocked: nameLocked ?? this.nameLocked,
        lastSeenAt: lastSeenAt,
        version: version ?? this.version,
        arch: arch ?? this.arch,
        binarySha256: binarySha256 ?? this.binarySha256,
        mcpGateway: clearMcpGateway ? null : (mcpGateway ?? this.mcpGateway),
      );
}

class Session {
  const Session({
    required this.machineId,
    required this.agent,
    required this.sessionId,
    required this.displayName,
    required this.state,
    required this.message,
    this.confidence = '',
    this.attentionReason = '',
    this.updatedAt,
    this.startedAt,
    this.realUsage,
    this.machineName,
    this.cwd = '',
    this.lastAssistantMessage = '',
    this.parentSessionId = '',
    this.source = '',
  });

  final String machineId;
  final String agent;
  final String sessionId;
  final String displayName;
  final SessionState state;
  final String message;
  /// 状态可信度：exact（精确事件）| inferred（纯只读文件推断）
  final String confidence;
  /// 待确认具体原因（如 等待命令审批 / 等待用户提问 / 等待方案审批）
  final String attentionReason;
  final DateTime? updatedAt;
  /// 服务端首次入库时间；用于展示持续时长
  final DateTime? startedAt;
  /// 本会话真实用量（tokens）；null 表示服务端未下发
  final int? realUsage;
  final String? machineName;
  /// 完整项目路径
  final String cwd;
  /// Agent 最后一条完整输出
  final String lastAssistantMessage;
  /// 子代理的主会话 id；空表示主会话
  final String parentSessionId;
  final String source;

  bool get isRoot => parentSessionId.trim().isEmpty;
  bool get isInferred => confidence.trim().toLowerCase() == 'inferred';

  String get title {
    final m = message.trim();
    if (m.isNotEmpty) return m;
    return displayName;
  }

  String get projectPath {
    final full = cwd.trim();
    if (full.isNotEmpty) return full;
    return displayName;
  }

  String subtitle({String? machine}) {
    final parts = <String>[
      displayName,
      agent,
      if ((machine ?? machineName)?.isNotEmpty == true)
        (machine ?? machineName)!,
    ];
    return parts.where((e) => e.trim().isNotEmpty).join(' · ');
  }

  factory Session.fromJson(Map<String, dynamic> json) {
    return Session(
      machineId: '${json['machine_id'] ?? ''}',
      agent: '${json['agent'] ?? 'unknown'}',
      sessionId: '${json['session_id'] ?? ''}',
      displayName: '${json['display_name'] ?? json['session_id'] ?? ''}',
      state: sessionStateFrom('${json['state'] ?? ''}'),
      message: '${json['message'] ?? ''}',
      confidence: '${json['confidence'] ?? ''}'.trim(),
      attentionReason: '${json['attention_reason'] ?? ''}'.trim(),
      updatedAt: _parseTime(json['updated_at_ms'] ?? json['updated_at']),
      startedAt: _parseTime(json['started_at_ms'] ?? json['started_at']),
      realUsage: json.containsKey('real_usage') ? _asInt(json['real_usage']) : null,
      machineName:
          json['machine_name'] == null ? null : '${json['machine_name']}',
      cwd: '${json['cwd'] ?? ''}'.trim(),
      lastAssistantMessage: '${json['last_assistant_message'] ?? ''}',
      parentSessionId: '${json['parent_session_id'] ?? ''}'.trim(),
      source: '${json['source'] ?? ''}',
    );
  }

  Session copyWith({
    SessionState? state,
    String? message,
    String? confidence,
    String? attentionReason,
    String? machineName,
    String? cwd,
    String? lastAssistantMessage,
    String? parentSessionId,
    String? source,
    DateTime? updatedAt,
    DateTime? startedAt,
    int? realUsage,
  }) {
    return Session(
      machineId: machineId,
      agent: agent,
      sessionId: sessionId,
      displayName: displayName,
      state: state ?? this.state,
      message: message ?? this.message,
      confidence: confidence ?? this.confidence,
      attentionReason: attentionReason ?? this.attentionReason,
      updatedAt: updatedAt ?? this.updatedAt,
      startedAt: startedAt ?? this.startedAt,
      realUsage: realUsage ?? this.realUsage,
      machineName: machineName ?? this.machineName,
      cwd: cwd ?? this.cwd,
      lastAssistantMessage: lastAssistantMessage ?? this.lastAssistantMessage,
      parentSessionId: parentSessionId ?? this.parentSessionId,
      source: source ?? this.source,
    );
  }
}

/// 外观偏好（持久化为字符串 system/light/dark）。
enum AppThemeMode {
  system,
  light,
  dark;

  static AppThemeMode fromStorage(String? raw) {
    switch ((raw ?? '').toLowerCase()) {
      case 'light':
        return AppThemeMode.light;
      case 'dark':
        return AppThemeMode.dark;
      default:
        return AppThemeMode.system;
    }
  }

  String get storageValue => name;

  String get labelZh => switch (this) {
        AppThemeMode.system => '跟随系统',
        AppThemeMode.light => '浅色',
        AppThemeMode.dark => '深色',
      };
}

/// 克制中性色板预设（双模式均严格配对深浅两套精修配色）。
enum AppColorPreset {
  neutral,
  slate,
  warm;

  static AppColorPreset fromStorage(String? raw) {
    switch ((raw ?? '').toLowerCase()) {
      case 'slate':
        return AppColorPreset.slate;
      case 'warm':
        return AppColorPreset.warm;
      default:
        return AppColorPreset.neutral;
    }
  }

  String get storageValue => name;

  String get labelZh => switch (this) {
        AppColorPreset.neutral => '石墨纸白',
        AppColorPreset.slate => '冷岩薄雾',
        AppColorPreset.warm => '森墨暖砂',
      };
}

/// 单状态通知提醒方式：关闭 / 静默（仅通知栏，不响铃不震动） / 强提醒（横幅 + 响铃震动）。
enum NotificationLevel {
  off,
  silent,
  alert;

  static NotificationLevel fromStorage(
    String? raw, {
    NotificationLevel fallback = NotificationLevel.alert,
  }) {
    switch ((raw ?? '').trim().toLowerCase()) {
      case 'off':
        return NotificationLevel.off;
      case 'silent':
        return NotificationLevel.silent;
      case 'alert':
        return NotificationLevel.alert;
      default:
        return fallback;
    }
  }

  String get storageValue => name;

  bool get isEnabled => this != NotificationLevel.off;

  String get labelZh => switch (this) {
        NotificationLevel.off => '关闭',
        NotificationLevel.silent => '静默',
        NotificationLevel.alert => '强提醒',
      };
}

/// Windows 桌面端状态提醒通道：灵动岛播报或系统原生通知（二选一，与顶栏灵动岛常驻独立）。
enum DesktopNotifyChannel {
  island,
  native;

  static DesktopNotifyChannel fromStorage(
    String? raw, {
    DesktopNotifyChannel fallback = DesktopNotifyChannel.island,
  }) {
    switch ((raw ?? '').trim().toLowerCase()) {
      case 'island':
        return DesktopNotifyChannel.island;
      case 'native':
        return DesktopNotifyChannel.native;
      default:
        return fallback;
    }
  }

  String get storageValue => name;

  String get labelZh => switch (this) {
        DesktopNotifyChannel.island => '灵动岛',
        DesktopNotifyChannel.native => '系统通知',
      };
}

/// 桌面端连接运行模式：在线模式（连接远端服务端）或本地模式（桌面端单进程内置本地服务）。
enum ConnectionMode {
  online,
  local;

  static ConnectionMode fromStorage(String? raw) {
    switch ((raw ?? '').trim().toLowerCase()) {
      case 'local':
        return ConnectionMode.local;
      default:
        return ConnectionMode.online;
    }
  }

  String get storageValue => name;

  String get labelZh => switch (this) {
        ConnectionMode.online => '在线模式',
        ConnectionMode.local => '本地模式',
      };
}

class AppSettings {
  const AppSettings({
    this.baseUrl = '',
    this.apiKey = '',
    this.connectionMode = ConnectionMode.online,
    this.notifyEnabled = true,
    this.notifyConfirmLevel = NotificationLevel.alert,
    this.notifyWorkingLevel = NotificationLevel.silent,
    this.notifyDoneLevel = NotificationLevel.alert,
    this.notifyMutedMachines = const [],
    this.notifyMutedAgents = const [],
    this.quotaHiddenAgents = const [],
    this.notifyMuteInForeground = true,
    this.notifyDndEnabled = false,
    this.notifyDndStartMinute = 23 * 60,
    this.notifyDndEndMinute = 8 * 60,
    this.notifyDndAllowConfirm = true,
    this.demoMode = false,
    this.themeMode = AppThemeMode.system,
    this.colorPreset = AppColorPreset.neutral,
    this.islandEnabled = true,
    this.islandSproutEnabled = true,
    this.reducedMotion = false,
    this.desktopNotifyChannel = DesktopNotifyChannel.island,
    this.desktopMonitorEnabled = true,
    this.autoCheckUpdates = true,
    this.ignoredUpdateTag = '',
  });

  /// 已保存的在线/远端服务端地址与密钥（切到本地模式时绝不覆盖）。
  final String baseUrl;
  final String apiKey;

  /// 连接模式（默认 online，保障老版本升级后无缝停留在在线模式）。
  final ConnectionMode connectionMode;

  /// 通知总开关（独立控制，关闭某子项不会联动关闭总开关）。
  final bool notifyEnabled;

  /// 各状态提醒等级：关闭 / 静默 / 强提醒。
  final NotificationLevel notifyConfirmLevel;
  final NotificationLevel notifyWorkingLevel;
  final NotificationLevel notifyDoneLevel;

  /// 屏蔽通知的设备 ID 列表（空表示全部设备开启）。
  final List<String> notifyMutedMachines;

  /// 屏蔽通知的代理渠道列表（小写 slug，空表示全部渠道开启）。
  final List<String> notifyMutedAgents;

  /// 订阅额度中隐藏展示与预警的代理列表（小写 slug，空表示全部展示）。
  final List<String> quotaHiddenAgents;

  /// 应用在前台时不弹出系统通知横幅（移动端与桌面原生通知共用）。
  final bool notifyMuteInForeground;

  /// 夜间/定时免打扰开关及起止时间（自 00:00 起的分钟数，0..1439）。
  final bool notifyDndEnabled;
  final int notifyDndStartMinute;
  final int notifyDndEndMinute;

  /// 免打扰期间是否允许「需确认」穿透提醒。
  final bool notifyDndAllowConfirm;

  final bool demoMode;
  final AppThemeMode themeMode;
  final AppColorPreset colorPreset;

  /// Windows 灵动岛总开关（独立控制关主窗后是否常驻顶栏状态胶囊）。
  final bool islandEnabled;

  /// 灵动岛轻芽动态生长态开关（按实时会话状态与今日产出变化嫩芽形态）。
  final bool islandSproutEnabled;

  /// 应用内「精简动效」开关（与系统“减弱动态效果”联动生效，开启后收敛位移、弹性与循环动效）。
  final bool reducedMotion;

  /// Windows 桌面端状态提醒通道：灵动岛播报 / 系统原生通知（二选一）。
  final DesktopNotifyChannel desktopNotifyChannel;

  /// 桌面端（Windows / Linux）内置监测端进程托管开关。
  final bool desktopMonitorEnabled;

  /// 是否在启动后及定时在后台静默检查新版本。
  final bool autoCheckUpdates;

  /// 用户选择「忽略此版本」的发布标签（仅抑制右下角主动弹出提示）。
  final String ignoredUpdateTag;

  bool get notifyConfirm => notifyConfirmLevel.isEnabled;
  bool get notifyWorking => notifyWorkingLevel.isEnabled;
  bool get notifyDone => notifyDoneLevel.isEnabled;

  bool get isLocalMode => !demoMode && connectionMode == ConnectionMode.local;
  bool get isOnlineMode => !demoMode && connectionMode == ConnectionMode.online;
  bool get hasOnlineCredentials =>
      baseUrl.trim().isNotEmpty && apiKey.trim().isNotEmpty;

  bool get isConfigured => demoMode || isLocalMode || hasOnlineCredentials;

  /// 指定状态配置的原始提醒级别（不考虑总开关与过滤规则）。
  NotificationLevel rawLevelFor(SessionState state) => switch (state) {
        SessionState.confirm => notifyConfirmLevel,
        SessionState.working => notifyWorkingLevel,
        SessionState.done => notifyDoneLevel,
        SessionState.idle => NotificationLevel.off,
      };

  /// 判断指定时刻是否处于免打扰时段内（支持跨午夜，如 23:00–08:00）。
  bool isInQuietHours([DateTime? now]) {
    if (!notifyDndEnabled) return false;
    final t = (now ?? DateTime.now()).toLocal();
    final cur = t.hour * 60 + t.minute;
    final start = notifyDndStartMinute.clamp(0, 1439);
    final end = notifyDndEndMinute.clamp(0, 1439);
    if (start == end) return true;
    if (start < end) {
      return cur >= start && cur < end;
    }
    return cur >= start || cur < end;
  }

  /// 计算一条状态变更最终应采用的提醒级别（综合总开关、设备/渠道过滤、免打扰）。
  NotificationLevel effectiveNotificationLevel({
    required SessionState state,
    String machineId = '',
    String agent = '',
    DateTime? now,
  }) {
    if (!notifyEnabled) return NotificationLevel.off;
    final base = rawLevelFor(state);
    if (!base.isEnabled) return NotificationLevel.off;

    final mid = machineId.trim();
    if (mid.isNotEmpty && notifyMutedMachines.contains(mid)) {
      return NotificationLevel.off;
    }
    final ag = agent.trim().toLowerCase();
    if (ag.isNotEmpty &&
        notifyMutedAgents.any((e) => e.trim().toLowerCase() == ag)) {
      return NotificationLevel.off;
    }
    if (isInQuietHours(now)) {
      if (state == SessionState.confirm && notifyDndAllowConfirm) {
        return base;
      }
      return NotificationLevel.off;
    }
    return base;
  }

  bool isQuotaAgentHidden(String agent) {
    final ag = agent.trim().toLowerCase();
    if (ag.isEmpty) return false;
    return quotaHiddenAgents.any((e) => e.trim().toLowerCase() == ag);
  }

  AppSettings copyWith({
    String? baseUrl,
    String? apiKey,
    ConnectionMode? connectionMode,
    bool? notifyEnabled,
    NotificationLevel? notifyConfirmLevel,
    NotificationLevel? notifyWorkingLevel,
    NotificationLevel? notifyDoneLevel,
    bool? notifyConfirm,
    bool? notifyWorking,
    bool? notifyDone,
    List<String>? notifyMutedMachines,
    List<String>? notifyMutedAgents,
    List<String>? quotaHiddenAgents,
    bool? notifyMuteInForeground,
    bool? notifyDndEnabled,
    int? notifyDndStartMinute,
    int? notifyDndEndMinute,
    bool? notifyDndAllowConfirm,
    bool? demoMode,
    AppThemeMode? themeMode,
    AppColorPreset? colorPreset,
    bool? islandEnabled,
    bool? islandSproutEnabled,
    bool? reducedMotion,
    DesktopNotifyChannel? desktopNotifyChannel,
    bool? desktopMonitorEnabled,
    bool? autoCheckUpdates,
    String? ignoredUpdateTag,
  }) {
    NotificationLevel resolveLevel(
      NotificationLevel? explicit,
      bool? boolFlag,
      NotificationLevel current,
      NotificationLevel defaultOn,
    ) {
      if (explicit != null) return explicit;
      if (boolFlag != null) {
        if (!boolFlag) return NotificationLevel.off;
        return current.isEnabled ? current : defaultOn;
      }
      return current;
    }

    return AppSettings(
      baseUrl: baseUrl ?? this.baseUrl,
      apiKey: apiKey ?? this.apiKey,
      connectionMode: connectionMode ?? this.connectionMode,
      notifyEnabled: notifyEnabled ?? this.notifyEnabled,
      notifyConfirmLevel: resolveLevel(
        notifyConfirmLevel,
        notifyConfirm,
        this.notifyConfirmLevel,
        NotificationLevel.alert,
      ),
      notifyWorkingLevel: resolveLevel(
        notifyWorkingLevel,
        notifyWorking,
        this.notifyWorkingLevel,
        NotificationLevel.silent,
      ),
      notifyDoneLevel: resolveLevel(
        notifyDoneLevel,
        notifyDone,
        this.notifyDoneLevel,
        NotificationLevel.alert,
      ),
      notifyMutedMachines: notifyMutedMachines ?? this.notifyMutedMachines,
      notifyMutedAgents: notifyMutedAgents ?? this.notifyMutedAgents,
      quotaHiddenAgents: quotaHiddenAgents ?? this.quotaHiddenAgents,
      notifyMuteInForeground:
          notifyMuteInForeground ?? this.notifyMuteInForeground,
      notifyDndEnabled: notifyDndEnabled ?? this.notifyDndEnabled,
      notifyDndStartMinute: notifyDndStartMinute ?? this.notifyDndStartMinute,
      notifyDndEndMinute: notifyDndEndMinute ?? this.notifyDndEndMinute,
      notifyDndAllowConfirm:
          notifyDndAllowConfirm ?? this.notifyDndAllowConfirm,
      demoMode: demoMode ?? this.demoMode,
      themeMode: themeMode ?? this.themeMode,
      colorPreset: colorPreset ?? this.colorPreset,
      islandEnabled: islandEnabled ?? this.islandEnabled,
      islandSproutEnabled: islandSproutEnabled ?? this.islandSproutEnabled,
      reducedMotion: reducedMotion ?? this.reducedMotion,
      desktopNotifyChannel: desktopNotifyChannel ?? this.desktopNotifyChannel,
      desktopMonitorEnabled:
          desktopMonitorEnabled ?? this.desktopMonitorEnabled,
      autoCheckUpdates: autoCheckUpdates ?? this.autoCheckUpdates,
      ignoredUpdateTag: ignoredUpdateTag ?? this.ignoredUpdateTag,
    );
  }
}

DateTime? _parseTime(dynamic v) {
  if (v == null) return null;
  if (v is DateTime) return v;
  if (v is num) {
    final n = v.toInt();
    if (n <= 0) return null;
    // 大于 1e12 视为 UTC 毫秒时间戳，否则按秒换算并过滤 1972 年以前的哨兵零值。
    final ms = n > 1000000000000 ? n : (n > 63072000 ? n * 1000 : 0);
    if (ms <= 63072000000) return null;
    return DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toLocal();
  }
  final s = '$v'.trim();
  if (s.isEmpty || s.startsWith('0001-01-01')) return null;
  final numeric = int.tryParse(s);
  if (numeric != null && numeric > 63072000) {
    final ms = numeric > 1000000000000 ? numeric : numeric * 1000;
    return DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toLocal();
  }
  return DateTime.tryParse(s);
}

class UsageMetrics {
  const UsageMetrics({
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.reasoningTokens = 0,
    this.cacheWriteTokens = 0,
    this.cacheWrite1hTokens = 0,
    this.cacheHitTokens = 0,
    this.realUsage = 0,
    this.cacheHitRate,
    this.estimatedCostUsd,
    this.cacheSavedUsd,
    this.eventCount = 0,
    this.priced = false,
    this.avgTtftMs,
    this.p50TtftMs,
    this.p90TtftMs,
    this.ttftCount = 0,
    this.avgTps,
    this.peakTps,
    this.tpsMode = '',
    this.tpsCount = 0,
    this.totalDurationMs = 0,
  });

  final int inputTokens;
  final int outputTokens;
  final int reasoningTokens;
  final int cacheWriteTokens;
  final int cacheWrite1hTokens;
  final int cacheHitTokens;
  final int realUsage;
  final double? cacheHitRate;
  final double? estimatedCostUsd;
  final double? cacheSavedUsd;
  final int eventCount;
  final bool priced;
  final int? avgTtftMs;
  final int? p50TtftMs;
  final int? p90TtftMs;
  final int ttftCount;
  final double? avgTps;
  final double? peakTps;
  final String tpsMode; // stream | whole | ''
  final int tpsCount;
  final int totalDurationMs;

  int get outputTotal => outputTokens + reasoningTokens;

  /// 思考词元占总输出的比例（无思考词元时为 null）。
  double? get reasoningRatio {
    final total = outputTotal;
    if (total <= 0 || reasoningTokens <= 0) return null;
    return reasoningTokens / total;
  }

  /// 缓存命中率：优先使用服务端下发值，缺省时按输入构成自动兜底计算。
  double? get effectiveCacheHitRate {
    if (cacheHitRate != null) return cacheHitRate;
    final den = cacheHitTokens + cacheWriteTokens + inputTokens;
    if (den <= 0) return null;
    return cacheHitTokens / den;
  }

  factory UsageMetrics.fromJson(Map<String, dynamic> json) {
    return UsageMetrics(
      inputTokens: _asInt(json['input_tokens']),
      outputTokens: _asInt(json['output_tokens']),
      reasoningTokens: _asInt(json['reasoning_tokens']),
      cacheWriteTokens: _asInt(json['cache_write_tokens']),
      cacheWrite1hTokens: _asInt(json['cache_write_1h_tokens']),
      cacheHitTokens:
          _asInt(json['cache_read_tokens'] ?? json['cache_hit_tokens']),
      realUsage: _asInt(json['real_usage']),
      cacheHitRate: _asDouble(json['cache_hit_rate']),
      estimatedCostUsd: _asDouble(json['estimated_cost_usd']),
      cacheSavedUsd: _asDouble(json['cache_saved_usd']),
      eventCount: _asInt(json['event_count']),
      priced: json['priced'] == true,
      avgTtftMs: json['avg_ttft_ms'] == null ? null : _asInt(json['avg_ttft_ms']),
      p50TtftMs: json['p50_ttft_ms'] == null ? null : _asInt(json['p50_ttft_ms']),
      p90TtftMs: json['p90_ttft_ms'] == null ? null : _asInt(json['p90_ttft_ms']),
      ttftCount: _asInt(json['ttft_count']),
      avgTps: _asDouble(json['avg_tps']),
      peakTps: _asDouble(json['peak_tps']),
      tpsMode: '${json['tps_mode'] ?? ''}',
      tpsCount: _asInt(json['tps_count']),
      totalDurationMs: _asInt(json['total_duration_ms']),
    );
  }
}

class UsageSummary {
  const UsageSummary({
    required this.from,
    required this.to,
    required this.metrics,
    this.previousMetrics,
  });

  final DateTime? from;
  final DateTime? to;
  final UsageMetrics metrics;
  final UsageMetrics? previousMetrics;

  factory UsageSummary.fromJson(Map<String, dynamic> json) {
    final prevRaw = json['previous_metrics'];
    return UsageSummary(
      from: _parseTime(json['from_ms'] ?? json['from']),
      to: _parseTime(json['to_ms'] ?? json['to']),
      metrics: UsageMetrics.fromJson(json),
      previousMetrics: prevRaw is Map
          ? UsageMetrics.fromJson(prevRaw.cast<String, dynamic>())
          : null,
    );
  }
}

/// 单会话消耗榜或单会话详情附带的元信息。
class UsageSessionMeta {
  const UsageSessionMeta({
    this.machineId = '',
    this.machineName = '',
    this.agent = '',
    this.sessionId = '',
    this.parentSessionId = '',
    this.title = '',
    this.cwd = '',
    this.models = const [],
    this.firstAt,
    this.lastAt,
    this.durationSec = 0,
    this.turnCount = 0,
    this.subagentCount = 0,
  });

  final String machineId;
  final String machineName;
  final String agent;
  final String sessionId;
  final String parentSessionId;
  final String title;
  final String cwd;
  final List<String> models;
  final DateTime? firstAt;
  final DateTime? lastAt;
  final int durationSec;
  final int turnCount;
  final int subagentCount;

  factory UsageSessionMeta.fromJson(Map<String, dynamic> json) {
    final modelsRaw = json['models'];
    final models = modelsRaw is List
        ? modelsRaw.map((e) => '$e').where((e) => e.isNotEmpty).toList()
        : const <String>[];
    return UsageSessionMeta(
      machineId: '${json['machine_id'] ?? ''}',
      machineName: '${json['machine_name'] ?? ''}',
      agent: '${json['agent'] ?? ''}',
      sessionId: '${json['session_id'] ?? ''}',
      parentSessionId: '${json['parent_session_id'] ?? ''}',
      title: '${json['title'] ?? ''}',
      cwd: '${json['cwd'] ?? ''}',
      models: models,
      firstAt: _parseTime(json['first_at_ms'] ?? json['first_at']),
      lastAt: _parseTime(json['last_at_ms'] ?? json['last_at']),
      durationSec: _asInt(json['duration_sec']),
      turnCount: _asInt(json['turn_count']),
      subagentCount: _asInt(json['subagent_count']),
    );
  }

  Map<String, dynamic> toJson() => {
        'machine_id': machineId,
        'machine_name': machineName,
        'agent': agent,
        'session_id': sessionId,
        if (parentSessionId.isNotEmpty) 'parent_session_id': parentSessionId,
        if (title.isNotEmpty) 'title': title,
        if (cwd.isNotEmpty) 'cwd': cwd,
        if (models.isNotEmpty) 'models': models,
        if (firstAt != null) 'first_at_ms': firstAt!.toUtc().millisecondsSinceEpoch,
        if (lastAt != null) 'last_at_ms': lastAt!.toUtc().millisecondsSinceEpoch,
        if (durationSec > 0) 'duration_sec': durationSec,
        if (turnCount > 0) 'turn_count': turnCount,
        if (subagentCount > 0) 'subagent_count': subagentCount,
      };
}

class UsageBreakdownGroup {
  const UsageBreakdownGroup({
    required this.key,
    required this.metrics,
    this.sessionMeta,
  });

  final String key;
  final UsageMetrics metrics;
  final UsageSessionMeta? sessionMeta;

  factory UsageBreakdownGroup.fromJson(Map<String, dynamic> json) {
    final rawMeta = json['session_meta'];
    return UsageBreakdownGroup(
      key: '${json['key'] ?? ''}',
      metrics: UsageMetrics.fromJson(json),
      sessionMeta: rawMeta is Map
          ? UsageSessionMeta.fromJson(rawMeta.cast<String, dynamic>())
          : null,
    );
  }
}

class UsageBreakdown {
  const UsageBreakdown({
    required this.from,
    required this.to,
    required this.groupBy,
    required this.groups,
  });

  final DateTime? from;
  final DateTime? to;
  final String groupBy;
  final List<UsageBreakdownGroup> groups;

  factory UsageBreakdown.fromJson(Map<String, dynamic> json) {
    final list =
        (json['groups'] as List? ?? const []).cast<Map<String, dynamic>>();
    return UsageBreakdown(
      from: _parseTime(json['from_ms'] ?? json['from']),
      to: _parseTime(json['to_ms'] ?? json['to']),
      groupBy: '${json['group_by'] ?? 'model'}',
      groups: list.map(UsageBreakdownGroup.fromJson).toList(),
    );
  }
}

/// 多周期趋势序列点（GET /api/v2/usage/trends）。
class UsageTrendBucket {
  const UsageTrendBucket({
    required this.bucket,
    this.bucketStart,
    this.dimensionKey = '',
    this.metrics = const UsageMetrics(),
  });

  final String bucket;
  final DateTime? bucketStart;
  final String dimensionKey;
  final UsageMetrics metrics;

  factory UsageTrendBucket.fromJson(Map<String, dynamic> json) {
    return UsageTrendBucket(
      bucket: '${json['bucket'] ?? ''}',
      bucketStart: _parseTime(json['bucket_start_ms'] ?? json['bucket_start']),
      dimensionKey: '${json['dimension_key'] ?? ''}',
      metrics: UsageMetrics.fromJson(json),
    );
  }
}

/// 多周期趋势响应（GET /api/v2/usage/trends）。
class UsageTrendsData {
  const UsageTrendsData({
    this.period = 'days7',
    this.from,
    this.to,
    this.groupBy = 'day',
    this.series = const [],
    this.previousSeries = const [],
  });

  final String period;
  final DateTime? from;
  final DateTime? to;
  final String groupBy;
  final List<UsageTrendBucket> series;
  final List<UsageTrendBucket> previousSeries;

  factory UsageTrendsData.fromJson(Map<String, dynamic> json) {
    return UsageTrendsData(
      period: '${json['period'] ?? 'days7'}',
      from: _parseTime(json['from_ms'] ?? json['from']),
      to: _parseTime(json['to_ms'] ?? json['to']),
      groupBy: '${json['group_by'] ?? 'day'}',
      series: (json['series'] as List? ?? const [])
          .whereType<Map>()
          .map((e) => UsageTrendBucket.fromJson(e.cast<String, dynamic>()))
          .toList(),
      previousSeries: (json['previous_series'] as List? ?? const [])
          .whereType<Map>()
          .map((e) => UsageTrendBucket.fromJson(e.cast<String, dynamic>()))
          .toList(),
    );
  }
}

/// 24 周热力图单日单元格（GET /api/v2/usage/heatmap）。
class UsageHeatmapCell {
  const UsageHeatmapCell({
    required this.date,
    this.dayStart,
    this.weekday = 0,
    this.weekIndex = 0,
    this.realUsage = 0,
    this.estimatedCostUsd,
    this.eventCount = 0,
    this.intensityLevel = 0,
  });

  final String date;
  final DateTime? dayStart;
  final int weekday;
  final int weekIndex;
  final int realUsage;
  final double? estimatedCostUsd;
  final int eventCount;
  final int intensityLevel;

  factory UsageHeatmapCell.fromJson(Map<String, dynamic> json) {
    return UsageHeatmapCell(
      date: '${json['date'] ?? ''}',
      dayStart: _parseTime(json['day_start_ms'] ?? json['day_start']),
      weekday: _asInt(json['weekday']),
      weekIndex: _asInt(json['week_index']),
      realUsage: _asInt(json['real_usage']),
      estimatedCostUsd: _asDouble(json['estimated_cost_usd']),
      eventCount: _asInt(json['event_count']),
      intensityLevel: _asInt(json['intensity_level']),
    );
  }
}

/// 24 周活动热力图响应（GET /api/v2/usage/heatmap）。
class UsageHeatmapData {
  const UsageHeatmapData({
    this.from,
    this.to,
    this.weeks = 24,
    this.activeDays = 0,
    this.maxDailyUsage = 0,
    this.cells = const [],
  });

  final DateTime? from;
  final DateTime? to;
  final int weeks;
  final int activeDays;
  final int maxDailyUsage;
  final List<UsageHeatmapCell> cells;

  factory UsageHeatmapData.fromJson(Map<String, dynamic> json) {
    return UsageHeatmapData(
      from: _parseTime(json['from_ms'] ?? json['from']),
      to: _parseTime(json['to_ms'] ?? json['to']),
      weeks: _asInt(json['weeks']),
      activeDays: _asInt(json['active_days']),
      maxDailyUsage: _asInt(json['max_daily_usage']),
      cells: (json['cells'] as List? ?? const [])
          .whereType<Map>()
          .map((e) => UsageHeatmapCell.fromJson(e.cast<String, dynamic>()))
          .toList(),
    );
  }
}

/// 7x24 作息节律矩阵单元格（GET /api/v2/usage/rhythm）。
class UsageRhythmCell {
  const UsageRhythmCell({
    this.weekday = 0,
    this.hour = 0,
    this.realUsage = 0,
    this.estimatedCostUsd,
    this.eventCount = 0,
  });

  final int weekday;
  final int hour;
  final int realUsage;
  final double? estimatedCostUsd;
  final int eventCount;

  factory UsageRhythmCell.fromJson(Map<String, dynamic> json) {
    return UsageRhythmCell(
      weekday: _asInt(json['weekday']),
      hour: _asInt(json['hour']),
      realUsage: _asInt(json['real_usage']),
      estimatedCostUsd: _asDouble(json['estimated_cost_usd']),
      eventCount: _asInt(json['event_count']),
    );
  }
}

/// 7x24 作息节律响应（GET /api/v2/usage/rhythm）。
class UsageRhythmData {
  const UsageRhythmData({
    this.from,
    this.to,
    this.peakWeekday,
    this.peakHour,
    this.cells = const [],
  });

  final DateTime? from;
  final DateTime? to;
  final int? peakWeekday;
  final int? peakHour;
  final List<UsageRhythmCell> cells;

  factory UsageRhythmData.fromJson(Map<String, dynamic> json) {
    return UsageRhythmData(
      from: _parseTime(json['from_ms'] ?? json['from']),
      to: _parseTime(json['to_ms'] ?? json['to']),
      peakWeekday:
          json['peak_weekday'] == null ? null : _asInt(json['peak_weekday']),
      peakHour: json['peak_hour'] == null ? null : _asInt(json['peak_hour']),
      cells: (json['cells'] as List? ?? const [])
          .whereType<Map>()
          .map((e) => UsageRhythmCell.fromJson(e.cast<String, dynamic>()))
          .toList(),
    );
  }
}

/// 多维交叉过滤排行榜单项（GET /api/v2/usage/rankings）。
class UsageRankingItem {
  const UsageRankingItem({
    this.rank = 0,
    required this.key,
    this.label = '',
    this.sharePct = 0,
    this.sessionMeta,
    this.metrics = const UsageMetrics(),
  });

  final int rank;
  final String key;
  final String label;
  final double sharePct;
  final UsageSessionMeta? sessionMeta;
  final UsageMetrics metrics;

  factory UsageRankingItem.fromJson(Map<String, dynamic> json) {
    final rawMeta = json['session_meta'];
    return UsageRankingItem(
      rank: _asInt(json['rank']),
      key: '${json['key'] ?? ''}',
      label: '${json['label'] ?? ''}',
      sharePct: _asDouble(json['share_pct']) ?? 0,
      sessionMeta: rawMeta is Map
          ? UsageSessionMeta.fromJson(rawMeta.cast<String, dynamic>())
          : null,
      metrics: UsageMetrics.fromJson(json),
    );
  }
}

/// 多维交叉过滤排行榜响应（GET /api/v2/usage/rankings）。
class UsageRankingsData {
  const UsageRankingsData({
    this.from,
    this.to,
    this.dimension = 'model',
    this.items = const [],
  });

  final DateTime? from;
  final DateTime? to;
  final String dimension;
  final List<UsageRankingItem> items;

  factory UsageRankingsData.fromJson(Map<String, dynamic> json) {
    return UsageRankingsData(
      from: _parseTime(json['from_ms'] ?? json['from']),
      to: _parseTime(json['to_ms'] ?? json['to']),
      dimension: '${json['dimension'] ?? 'model'}',
      items: (json['items'] as List? ?? const [])
          .whereType<Map>()
          .map((e) => UsageRankingItem.fromJson(e.cast<String, dynamic>()))
          .toList(),
    );
  }
}

int _asInt(dynamic v) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  return int.tryParse('$v') ?? 0;
}

double? _asDouble(dynamic v) {
  if (v == null) return null;
  if (v is double) return v;
  if (v is num) return v.toDouble();
  return double.tryParse('$v');
}


List<Session> sortActiveSessions(Iterable<Session> input) {
  final list = input.where((s) => s.state.isActive).toList();
  list.sort((a, b) {
    final c = a.state.sortRank.compareTo(b.state.sortRank);
    if (c != 0) return c;
    final at = a.updatedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
    final bt = b.updatedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
    return bt.compareTo(at);
  });
  return list;
}

/// 远程升级 5 个核心阶段常量（与后端 apitypes.CommandStage* 保持一致）。
class UpgradeStage {
  static const queued = 'queued';
  static const downloading = 'downloading';
  static const verifying = 'verifying';
  static const restarting = 'restarting';
  static const awaitingOnline = 'awaiting_online';
  static const completed = 'completed';
  static const rolledBack = 'rolled_back';
  static const failed = 'failed';

  static const steps = <({String key, String label})>[
    (key: queued, label: '排队'),
    (key: downloading, label: '下载'),
    (key: verifying, label: '预检'),
    (key: restarting, label: '重启'),
    (key: awaitingOnline, label: '上线'),
  ];
}

class MachineCommand {
  const MachineCommand({
    required this.id,
    required this.machineId,
    required this.app,
    required this.type,
    required this.status,
    this.stage = '',
    this.stageMessage = '',
    this.progress = 0,
    this.targetVersion = '',
    this.errorMessage = '',
    this.resultJson = '',
    this.createdAt,
    this.updatedAt,
    this.startedAt,
    this.finishedAt,
    this.leaseUntil,
  });

  final String id;
  final String machineId;
  final String app;
  final String type;
  final String status;
  final String stage;
  final String stageMessage;
  final int progress;
  final String targetVersion;
  final String errorMessage;
  final String resultJson;
  final DateTime? createdAt;
  final DateTime? updatedAt;
  final DateTime? startedAt;
  final DateTime? finishedAt;
  final DateTime? leaseUntil;

  bool get isTerminal =>
      status == 'succeeded' ||
      status == 'failed' ||
      status == 'rolled_back' ||
      status == 'timed_out' ||
      status == 'cancelled';

  bool get isActive => !isTerminal;
  bool get isSuccess => status == 'succeeded';
  bool get isRolledBack => status == 'rolled_back';
  bool get isTimedOut => status == 'timed_out';
  bool get isSelfUpdate => type == 'self_update';

  /// 当前处于 5 步升级流程中的索引（0..4；全部完成为 5；未知失败阶段为 -1）。
  int get upgradeStepIndex {
    if (isSuccess || stage == UpgradeStage.completed) return 5;
    final explicit = _stepIndexForStage(stage);
    if (explicit != null) return explicit;
    if (stage == UpgradeStage.failed || status == 'failed') {
      final map = resultMap;
      if (map != null) {
        final fromResult = _stepIndexForStage(
          '${map['failed_stage'] ?? map['stage'] ?? ''}'.trim(),
        );
        if (fromResult != null) return fromResult;
      }
      if (progress >= 100) return 2;
      if (progress > 0) return 1;
      return -1;
    }
    return status == 'running' ? 1 : 0;
  }

  static int? _stepIndexForStage(String rawStage) => switch (rawStage) {
        UpgradeStage.queued => 0,
        UpgradeStage.downloading => 1,
        UpgradeStage.verifying => 2,
        UpgradeStage.restarting => 3,
        UpgradeStage.awaitingOnline => 4,
        UpgradeStage.rolledBack => 4,
        _ => null,
      };

  /// 紧凑状态标签（用于列表行与卡片徽章）。
  String get shortStageLabel {
    if (isSuccess) return '已升级';
    if (isRolledBack) return '已回滚旧版';
    if (isTimedOut) return '升级超时';
    if (status == 'failed') return '升级失败';
    if (status == 'cancelled') return '已取消';
    return switch (stage) {
      UpgradeStage.downloading =>
        progress > 0 ? '下载中 $progress%' : '下载中',
      UpgradeStage.verifying => '校验预检中',
      UpgradeStage.restarting => '替换重启中',
      UpgradeStage.awaitingOnline => '等待上线',
      _ => status == 'running' ? '准备中' : '排队中',
    };
  }

  /// 面向用户的当前步骤说明。
  String get displayMessage {
    if (stageMessage.trim().isNotEmpty) return stageMessage.trim();
    if (errorMessage.trim().isNotEmpty) return errorMessage.trim();
    if (isSuccess) return '新版本已上线，升级完成';
    if (isRolledBack) return '新版本启动异常，已自动回滚至旧版本';
    if (isTimedOut) return '等待设备响应或上线超时';
    if (status == 'failed') return '升级执行失败';
    return switch (stage) {
      UpgradeStage.downloading =>
        progress > 0 ? '正在下载安装包（$progress%）' : '正在下载新版本安装包',
      UpgradeStage.verifying => '正在校验完整性并试跑自检',
      UpgradeStage.restarting => '预检通过，正在备份旧版并替换重启',
      UpgradeStage.awaitingOnline => '替换完成，等待新版本重新上线确认',
      _ => '排队等待设备接收升级指令',
    };
  }

  /// 解析结构化回执数据（例如 get_usage_config / rescan_usage / self_update）。
  Map<String, dynamic>? get resultMap {
    final raw = resultJson.trim();
    if (raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.cast<String, dynamic>();
      }
    } catch (_) {}
    return null;
  }

  String get resolvedTargetVersion {
    if (targetVersion.trim().isNotEmpty) return targetVersion.trim();
    final map = resultMap;
    final toVer = '${map?['to_version'] ?? ''}'.trim();
    return toVer;
  }

  factory MachineCommand.fromJson(Map<String, dynamic> json) {
    var targetVer = '';
    final payload = json['payload'];
    if (payload is Map) {
      targetVer = '${payload['target_version'] ?? ''}'.trim();
    }
    return MachineCommand(
      id: '${json['id'] ?? json['command_id'] ?? ''}',
      machineId: '${json['machine_id'] ?? ''}',
      app: '${json['app'] ?? ''}',
      type: '${json['type'] ?? ''}',
      status: '${json['status'] ?? ''}',
      stage: '${json['stage'] ?? ''}',
      stageMessage: '${json['stage_message'] ?? ''}',
      progress: _asInt(json['progress']),
      targetVersion: targetVer,
      errorMessage: '${json['error_message'] ?? ''}',
      resultJson: '${json['result_json'] ?? ''}',
      createdAt: _parseTime(json['created_at_ms'] ?? json['created_at']),
      updatedAt: _parseTime(json['updated_at_ms'] ?? json['updated_at']),
      startedAt: _parseTime(json['started_at_ms'] ?? json['started_at']),
      finishedAt: _parseTime(json['finished_at_ms'] ?? json['finished_at']),
      leaseUntil: _parseTime(json['lease_until_ms'] ?? json['lease_until']),
    );
  }
}

/// 后端托管批量升级接口返回结果（POST /api/v2/upgrades/batch）。
class BatchUpgradeResult {
  const BatchUpgradeResult({
    this.commands = const [],
    this.skipped = const [],
  });

  final List<MachineCommand> commands;
  final List<String> skipped;

  Set<String> get _skippedSet =>
      skipped.map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();

  Set<String> get _commandMachineSet =>
      commands.map((c) => c.machineId.trim()).where((e) => e.isNotEmpty).toSet();

  /// 本次新进入升级队列的设备数（返回了新指令且不在 skipped 中）。
  int get startedCount {
    final skip = _skippedSet;
    return commands.where((c) => !skip.contains(c.machineId.trim())).length;
  }

  /// 因已在升级队列中而被去重跳过的设备数（同时出现在 skipped 与 commands 中）。
  int get alreadyQueuedCount {
    final cmdMids = _commandMachineSet;
    return _skippedSet.where(cmdMids.contains).length;
  }

  /// 入队失败或未能受理的设备数（在 skipped 中但未返回对应指令）。
  int get failedCount {
    final cmdMids = _commandMachineSet;
    return _skippedSet.where((mid) => !cmdMids.contains(mid)).length;
  }

  /// 生成批量提交反馈文案，准确区分新入队、已在队列与提交失败。
  String buildFeedbackMessage() {
    final started = startedCount;
    final alreadyQueued = alreadyQueuedCount;
    final failed = failedCount;
    if (started > 0) {
      final notes = <String>[
        if (alreadyQueued > 0) '$alreadyQueued 台已在队列中',
        if (failed > 0) '$failed 台提交失败',
      ];
      if (notes.isEmpty) {
        return '已提交 $started 台设备至后端升级队列，可随时切换页面查看进度';
      }
      return '已提交 $started 台设备至后端升级队列（${notes.join('，')}）';
    }
    if (alreadyQueued > 0 && failed > 0) {
      return '$alreadyQueued 台设备已在升级队列中，另有 $failed 台提交失败';
    }
    if (alreadyQueued > 0) {
      return '目标设备均已在升级队列中';
    }
    if (failed > 0) {
      return '$failed 台设备提交升级失败，请检查设备状态后重试';
    }
    return '未提交任何设备进入升级队列';
  }

  factory BatchUpgradeResult.fromJson(Map<String, dynamic> json) {
    final rawCmds = json['commands'];
    final cmds = rawCmds is List
        ? [
            for (final item in rawCmds)
              if (item is Map)
                MachineCommand.fromJson(item.cast<String, dynamic>()),
          ]
        : const <MachineCommand>[];
    final rawSkipped = json['skipped'];
    final skipped = rawSkipped is List
        ? [for (final item in rawSkipped) '$item'.trim()]
            .where((e) => e.isNotEmpty)
            .toList()
        : const <String>[];
    return BatchUpgradeResult(commands: cmds, skipped: skipped);
  }
}

/// 一次性设备配对令牌及复制即用的安装命令（POST /api/v2/pairing/tokens）。
class PairingTokenInfo {
  const PairingTokenInfo({
    required this.token,
    this.label = '',
    this.expiresAt,
    this.ttlSeconds = 600,
    this.serverUrl = '',
    this.linuxCmd = '',
    this.windowsCmd = '',
  });

  final String token;
  final String label;
  final DateTime? expiresAt;
  final int ttlSeconds;
  final String serverUrl;
  final String linuxCmd;
  final String windowsCmd;

  factory PairingTokenInfo.fromJson(Map<String, dynamic> json) {
    return PairingTokenInfo(
      token: '${json['token'] ?? ''}',
      label: '${json['label'] ?? ''}',
      expiresAt: _parseTime(json['expires_at_ms'] ?? json['expires_at']),
      ttlSeconds: _asInt(json['ttl_seconds']),
      serverUrl: '${json['server_url'] ?? ''}',
      linuxCmd: '${json['linux_cmd'] ?? ''}',
      windowsCmd: '${json['windows_cmd'] ?? ''}',
    );
  }
}

/// 服务端代理缓存的监测端发布包资产信息。
class ReleaseAssetInfo {
  const ReleaseAssetInfo({
    required this.name,
    required this.os,
    required this.arch,
    this.size = 0,
    this.sha256 = '',
    this.proxyPath = '',
    this.downloadUrl = '',
  });

  final String name;
  final String os;
  final String arch;
  final int size;
  final String sha256;
  final String proxyPath;
  final String downloadUrl;

  factory ReleaseAssetInfo.fromJson(Map<String, dynamic> json) {
    return ReleaseAssetInfo(
      name: '${json['name'] ?? ''}',
      os: '${json['os'] ?? ''}',
      arch: '${json['arch'] ?? ''}',
      size: _asInt(json['size']),
      sha256: '${json['sha256'] ?? ''}',
      proxyPath: '${json['proxy_path'] ?? ''}',
      downloadUrl: '${json['download_url'] ?? ''}',
    );
  }
}

/// 服务端最新监测端版本信息（GET /api/v2/releases/latest）。
class ReleaseInfo {
  const ReleaseInfo({
    required this.version,
    required this.tag,
    this.publishedAt,
    this.notes = '',
    this.assets = const [],
    this.appAssets = const [],
  });

  final String version;
  final String tag;
  final DateTime? publishedAt;
  final String notes;
  final List<ReleaseAssetInfo> assets;
  final List<ReleaseAssetInfo> appAssets;

  /// 按设备系统与架构匹配对应发行包资产；支持 v2 `qingya-{os}-{arch}[.exe]` 与旧版命名。
  ReleaseAssetInfo? assetFor(String platform, String arch) {
    final normOs = _normalizeAssetOs(platform);
    if (normOs.isEmpty) return null;
    final normArch = _normalizeAssetArch(arch);
    final osMatches = assets
        .where((a) => _effectiveAssetOs(a) == normOs)
        .toList(growable: false);
    if (osMatches.isEmpty) return null;
    if (normArch.isNotEmpty) {
      for (final a in osMatches) {
        if (_effectiveAssetArch(a) == normArch) return a;
      }
      return null;
    }
    if (osMatches.length == 1) return osMatches.first;
    return null;
  }

  static String _effectiveAssetOs(ReleaseAssetInfo asset) {
    final explicit = _normalizeAssetOs(asset.os);
    if (explicit.isNotEmpty) return explicit;
    final lower = asset.name.trim().toLowerCase();
    if (lower.contains('windows') || lower.endsWith('.exe')) return 'windows';
    if (lower.contains('linux')) return 'linux';
    if (lower.contains('darwin') || lower.contains('macos')) return 'darwin';
    return '';
  }

  static String _effectiveAssetArch(ReleaseAssetInfo asset) {
    final explicit = _normalizeAssetArch(asset.arch);
    if (explicit.isNotEmpty) return explicit;
    final lower = asset.name.trim().toLowerCase();
    if (lower.contains('arm64') || lower.contains('aarch64')) return 'arm64';
    if (lower.contains('amd64') ||
        lower.contains('x86_64') ||
        lower.contains('x64')) {
      return 'amd64';
    }
    return '';
  }

  static String _normalizeAssetOs(String raw) {
    final s = raw.trim().toLowerCase();
    if (s.contains('win')) return 'windows';
    if (s.contains('linux')) return 'linux';
    if (s.contains('darwin') || s.contains('mac')) return 'darwin';
    return s;
  }

  static String _normalizeAssetArch(String raw) {
    final s = raw.trim().toLowerCase();
    if (s == 'x86_64' || s == 'x64') return 'amd64';
    if (s == 'aarch64') return 'arm64';
    return s;
  }

  factory ReleaseInfo.fromJson(Map<String, dynamic> json) {
    final list =
        (json['assets'] as List? ?? const []).cast<Map<String, dynamic>>();
    final appList =
        (json['app_assets'] as List? ?? const []).cast<Map<String, dynamic>>();
    return ReleaseInfo(
      version: '${json['version'] ?? ''}',
      tag: '${json['tag'] ?? ''}',
      publishedAt: _parseTime(json['published_at_ms'] ?? json['published_at']),
      notes: '${json['notes'] ?? ''}',
      assets: list.map(ReleaseAssetInfo.fromJson).toList(),
      appAssets: appList.map(ReleaseAssetInfo.fromJson).toList(),
    );
  }
}

/// 远程监测端当前采集配置快照（由 get_usage_config / update_usage_config 返回）。
class MonitorUsageConfig {
  const MonitorUsageConfig({
    this.version = '',
    this.os = '',
    this.arch = '',
    this.configPath = '',
    this.usageEnabled = true,
    this.reportIntervalSec = 60,
    this.usageIntervalSec = 30,
    this.usageDiscoverSec = 600,
    this.quotaEnabled = false,
    this.quotaIntervalSec = 900,
    this.commandPollSec = 30,
    this.autostartEnabled = false,
    this.usageDisabledAgents = const [],
    this.usageWslMode = 'both',
    this.usageDirs = const {},
  });

  final String version;
  final String os;
  final String arch;
  final String configPath;
  final bool usageEnabled;
  final int reportIntervalSec;
  final int usageIntervalSec;
  final int usageDiscoverSec;
  final bool quotaEnabled;
  final int quotaIntervalSec;
  final int commandPollSec;
  final bool autostartEnabled;
  final List<String> usageDisabledAgents;
  final String usageWslMode;
  final Map<String, String> usageDirs;

  factory MonitorUsageConfig.fromJson(Map<String, dynamic> json) {
    final disabledRaw = json['usage_disabled_agents'] as List? ?? const [];
    final dirsRaw = json['usage_dirs'];
    final dirs = <String, String>{};
    if (dirsRaw is Map) {
      dirsRaw.forEach((k, v) {
        dirs['$k'] = '$v';
      });
    }
    return MonitorUsageConfig(
      version: '${json['version'] ?? ''}',
      os: '${json['os'] ?? ''}',
      arch: '${json['arch'] ?? ''}',
      configPath: '${json['config_path'] ?? ''}',
      usageEnabled: json['usage_enabled'] != false,
      reportIntervalSec: _asInt(json['report_interval_sec']) == 0
          ? 60
          : _asInt(json['report_interval_sec']),
      usageIntervalSec: _asInt(json['usage_interval_sec']) == 0
          ? 30
          : _asInt(json['usage_interval_sec']),
      usageDiscoverSec: _asInt(json['usage_discover_sec']) == 0
          ? 600
          : _asInt(json['usage_discover_sec']),
      quotaEnabled: json['quota_enabled'] == true,
      quotaIntervalSec: _asInt(json['quota_interval_sec']) == 0
          ? 900
          : _asInt(json['quota_interval_sec']),
      commandPollSec: _asInt(json['command_poll_sec']) == 0
          ? 30
          : _asInt(json['command_poll_sec']),
      autostartEnabled: json['autostart_enabled'] == true,
      usageDisabledAgents: disabledRaw
          .map((e) => '$e'.trim().toLowerCase())
          .where((e) => e.isNotEmpty)
          .toList(),
      usageWslMode: '${json['usage_wsl_mode'] ?? 'both'}',
      usageDirs: dirs,
    );
  }
}

/// 状态流转历史记录（GET /api/v2/history）。
class HistoryEntry {
  const HistoryEntry({
    required this.machineId,
    required this.agent,
    required this.sessionId,
    required this.toState,
    this.machineName = '',
    this.displayName = '',
    this.fromState,
    this.message = '',
    this.detail = '',
    this.durationSec = 0,
    this.at,
  });

  final String machineId;
  final String machineName;
  final String agent;
  final String sessionId;
  final String displayName;
  final SessionState? fromState;
  final SessionState toState;
  final String message;

  /// 本次状态流转的实质信息（如待确认原因或完成摘要），避免与会话标题重复。
  final String detail;

  /// 进入完成/确认前的工作阶段耗时（秒）。
  final int durationSec;
  final DateTime? at;

  String get title {
    final m = message.trim();
    if (m.isNotEmpty) return m;
    if (displayName.trim().isNotEmpty) return displayName.trim();
    return sessionId;
  }

  factory HistoryEntry.fromJson(Map<String, dynamic> json) {
    final rawFrom = '${json['from_state'] ?? json['prev_state'] ?? ''}'.trim();
    return HistoryEntry(
      machineId: '${json['machine_id'] ?? ''}',
      machineName: '${json['machine_name'] ?? ''}',
      agent: '${json['agent'] ?? 'unknown'}',
      sessionId: '${json['session_id'] ?? ''}',
      displayName: '${json['display_name'] ?? ''}',
      fromState: rawFrom.isEmpty ? null : sessionStateFrom(rawFrom),
      toState: sessionStateFrom('${json['to_state'] ?? json['state'] ?? ''}'),
      message: '${json['message'] ?? ''}',
      detail: '${json['detail'] ?? ''}',
      durationSec: _asInt(json['duration_sec']),
      at: _parseTime(json['at_ms'] ?? json['at']),
    );
  }
}

/// 单会话时间桶用量点。
class SessionUsagePoint {
  const SessionUsagePoint({
    required this.bucket,
    required this.metrics,
    this.at,
  });

  final String bucket;
  final DateTime? at;
  final UsageMetrics metrics;

  factory SessionUsagePoint.fromJson(Map<String, dynamic> json) {
    return SessionUsagePoint(
      bucket: '${json['bucket'] ?? ''}',
      at: _parseTime(json['at_ms'] ?? json['at']),
      metrics: UsageMetrics.fromJson(json),
    );
  }
}

/// 全量历史会话条目（GET /api/v2/sessions/history）。
class SessionHistoryItem {
  const SessionHistoryItem({
    required this.machineId,
    required this.machineName,
    required this.agent,
    required this.sessionId,
    required this.title,
    this.parentSessionId = '',
    this.cwd = '',
    this.models = const [],
    this.firstAt,
    this.lastAt,
    this.durationSec = 0,
    this.turnCount = 0,
    this.subagentCount = 0,
    this.metrics = const UsageMetrics(),
  });

  final String machineId;
  final String machineName;
  final String agent;
  final String sessionId;
  final String parentSessionId;
  final String title;
  final String cwd;
  final List<String> models;
  final DateTime? firstAt;
  final DateTime? lastAt;
  final int durationSec;
  final int turnCount;
  final int subagentCount;
  final UsageMetrics metrics;

  factory SessionHistoryItem.fromJson(Map<String, dynamic> json) {
    final modelsRaw = json['models'];
    final models = modelsRaw is List
        ? modelsRaw.map((e) => '$e').where((e) => e.isNotEmpty).toList()
        : const <String>[];
    return SessionHistoryItem(
      machineId: '${json['machine_id'] ?? ''}',
      machineName: '${json['machine_name'] ?? ''}',
      agent: '${json['agent'] ?? 'unknown'}',
      sessionId: '${json['session_id'] ?? ''}',
      parentSessionId: '${json['parent_session_id'] ?? ''}',
      title: '${json['title'] ?? ''}',
      cwd: '${json['cwd'] ?? ''}',
      models: models,
      firstAt: _parseTime(json['first_at_ms'] ?? json['first_at']),
      lastAt: _parseTime(json['last_at_ms'] ?? json['last_at']),
      durationSec: _asInt(json['duration_sec']),
      turnCount: _asInt(json['turn_count']),
      subagentCount: _asInt(json['subagent_count']),
      metrics: UsageMetrics.fromJson(json),
    );
  }
}

/// 分页历史会话响应（GET /api/v2/sessions/history）。
class SessionHistoryPage {
  const SessionHistoryPage({
    this.items = const [],
    this.total = 0,
    this.limit = 30,
    this.offset = 0,
    this.hasMore = false,
    this.nextCursor = '',
  });

  final List<SessionHistoryItem> items;
  final int total;
  final int limit;
  final int offset;
  final bool hasMore;
  final String nextCursor;

  factory SessionHistoryPage.fromJson(Map<String, dynamic> json) {
    final raw =
        (json['items'] as List? ?? const []).cast<Map<String, dynamic>>();
    return SessionHistoryPage(
      items: raw.map(SessionHistoryItem.fromJson).toList(),
      total: _asInt(json['total']),
      limit: _asInt(json['limit']),
      offset: _asInt(json['offset']),
      hasMore: json['has_more'] == true,
      nextCursor: '${json['next_cursor'] ?? ''}',
    );
  }
}

/// 主会话下归并的单个子代理统计拆解。
class SessionSubagentUsage {
  const SessionSubagentUsage({
    required this.sessionId,
    this.title = '',
    this.models = const [],
    this.firstAt,
    this.lastAt,
    this.durationSec = 0,
    this.turnCount = 0,
    this.metrics = const UsageMetrics(),
  });

  final String sessionId;
  final String title;
  final List<String> models;
  final DateTime? firstAt;
  final DateTime? lastAt;
  final int durationSec;
  final int turnCount;
  final UsageMetrics metrics;

  factory SessionSubagentUsage.fromJson(Map<String, dynamic> json) {
    final modelsRaw = json['models'];
    final models = modelsRaw is List
        ? modelsRaw.map((e) => '$e').where((e) => e.isNotEmpty).toList()
        : const <String>[];
    return SessionSubagentUsage(
      sessionId: '${json['session_id'] ?? ''}',
      title: '${json['title'] ?? ''}',
      models: models,
      firstAt: _parseTime(json['first_at_ms'] ?? json['first_at']),
      lastAt: _parseTime(json['last_at_ms'] ?? json['last_at']),
      durationSec: _asInt(json['duration_sec']),
      turnCount: _asInt(json['turn_count']),
      metrics: UsageMetrics.fromJson(json),
    );
  }
}

/// 单会话逐次上下文轨迹点与疑似缓存失效异常标注。
class SessionContextPoint {
  const SessionContextPoint({
    this.at,
    this.model = '',
    this.contextTokens = 0,
    this.inputTokens = 0,
    this.cacheHitTokens = 0,
    this.cacheHitRate,
    this.promptTier = 0,
    this.cacheAnomaly = false,
    this.anomalyReason = '',
    this.prevCacheRate,
    this.ttftMs = 0,
    this.tps,
    this.tpsMode = '',
  });

  final DateTime? at;
  final String model;
  final int contextTokens;
  final int inputTokens;
  final int cacheHitTokens;
  final double? cacheHitRate;
  final int promptTier;
  final bool cacheAnomaly;
  final String anomalyReason;
  final double? prevCacheRate;
  final int ttftMs;
  final double? tps;
  final String tpsMode;

  factory SessionContextPoint.fromJson(Map<String, dynamic> json) {
    return SessionContextPoint(
      at: _parseTime(json['at_ms'] ?? json['at']),
      model: '${json['model'] ?? ''}',
      contextTokens: _asInt(json['context_tokens']),
      inputTokens: _asInt(json['input_tokens']),
      cacheHitTokens:
          _asInt(json['cache_read_tokens'] ?? json['cache_hit_tokens']),
      cacheHitRate: _asDouble(json['cache_hit_rate']),
      promptTier: _asInt(json['prompt_tier']),
      cacheAnomaly: json['cache_anomaly'] == true,
      anomalyReason: '${json['anomaly_reason'] ?? ''}',
      prevCacheRate: _asDouble(json['prev_cache_rate']),
      ttftMs: _asInt(json['ttft_ms']),
      tps: _asDouble(json['tps']),
      tpsMode: '${json['tps_mode'] ?? ''}',
    );
  }
}

/// 单会话最新有效上下文窗口的语义词元构成快照（由监测端本机计算，服务端不存储原文）。
class SessionContextBreakdown {
  const SessionContextBreakdown({
    required this.agent,
    required this.sessionId,
    this.model = '',
    this.contextUsed = 0,
    this.contextLimit = 0,
    this.requestBudget = 0,
    this.source = 'estimated',
    this.updatedAt,
    this.toolResults = 0,
    this.assistantReplies = 0,
    this.subagentNotices = 0,
    this.systemTools = 0,
    this.userRules = 0,
    this.systemPrompt = 0,
    this.compactionSummary = 0,
    this.skills = 0,
    this.mcpTools = 0,
    this.userMessages = 0,
    this.systemOverhead = 0,
  });

  final String agent;
  final String sessionId;
  final String model;
  final int contextUsed;
  final int contextLimit;
  final int requestBudget;
  final String source; // exact | hybrid | estimated
  final DateTime? updatedAt;
  final int toolResults;
  final int assistantReplies;
  final int subagentNotices;
  final int systemTools;
  final int userRules;
  final int systemPrompt;
  final int compactionSummary;
  final int skills;
  final int mcpTools;
  final int userMessages;
  final int systemOverhead;

  int get totalBuckets =>
      toolResults +
      assistantReplies +
      subagentNotices +
      systemTools +
      userRules +
      systemPrompt +
      compactionSummary +
      skills +
      mcpTools +
      userMessages +
      systemOverhead;

  bool get hasAnyBucket => totalBuckets > 0;

  /// 优先采用模型上下文窗口上限；若未提供则退回单次请求预算。
  int get effectiveLimit => contextLimit > 0 ? contextLimit : requestBudget;

  /// 若存在独立请求压缩预算且小于窗口上限，则用于展示当前压缩水位。
  int get displayLimit =>
      requestBudget > 0 && requestBudget < effectiveLimit ? requestBudget : effectiveLimit;

  double? get usedRatio {
    final cap = displayLimit;
    if (cap <= 0) return null;
    return (contextUsed / cap).clamp(0.0, 1.0);
  }

  String get sourceLabel {
    switch (source) {
      case 'exact':
        return '原生实报';
      case 'hybrid':
        return '原生+估算';
      default:
        return '估算校准';
    }
  }

  factory SessionContextBreakdown.fromJson(Map<String, dynamic> json) {
    return SessionContextBreakdown(
      agent: '${json['agent'] ?? ''}',
      sessionId: '${json['session_id'] ?? ''}',
      model: '${json['model'] ?? ''}',
      contextUsed: _asInt(json['context_used']),
      contextLimit: _asInt(json['context_limit']),
      requestBudget: _asInt(json['request_budget']),
      source: '${json['source'] ?? 'estimated'}',
      updatedAt: _parseTime(json['updated_at_ms'] ?? json['updated_at']),
      toolResults: _asInt(json['tool_results']),
      assistantReplies: _asInt(json['assistant_replies']),
      subagentNotices: _asInt(json['subagent_notices']),
      systemTools: _asInt(json['system_tools']),
      userRules: _asInt(json['user_rules']),
      systemPrompt: _asInt(json['system_prompt']),
      compactionSummary: _asInt(json['compaction_summary']),
      skills: _asInt(json['skills']),
      mcpTools: _asInt(json['mcp_tools']),
      userMessages: _asInt(json['user_messages']),
      systemOverhead: _asInt(json['system_overhead']),
    );
  }
}

/// 单会话用量汇总、元信息、模型与子代理拆解及趋势曲线（GET /api/v2/usage/session）。
class SessionUsageData {
  const SessionUsageData({
    required this.machineId,
    required this.sessionId,
    this.agent = '',
    this.bucketMinutes = 5,
    this.meta,
    this.summary = const UsageMetrics(),
    this.models = const [],
    this.subagents = const [],
    this.series = const [],
    this.contextTrace = const [],
    this.contextBreakdown,
    this.cacheAnomalyCount = 0,
  });

  final String machineId;
  final String agent;
  final String sessionId;
  final int bucketMinutes;
  final UsageSessionMeta? meta;
  final UsageMetrics summary;
  final List<UsageBreakdownGroup> models;
  final List<SessionSubagentUsage> subagents;
  final List<SessionUsagePoint> series;
  final List<SessionContextPoint> contextTrace;
  final SessionContextBreakdown? contextBreakdown;
  final int cacheAnomalyCount;

  factory SessionUsageData.fromJson(Map<String, dynamic> json) {
    final modelsRaw =
        (json['models'] as List? ?? const []).cast<Map<String, dynamic>>();
    final subRaw =
        (json['subagents'] as List? ?? const []).cast<Map<String, dynamic>>();
    final seriesRaw =
        (json['series'] as List? ?? const []).cast<Map<String, dynamic>>();
    final traceRaw =
        (json['context_trace'] as List? ?? const []).cast<Map<String, dynamic>>();
    final sumRaw = json['summary'];
    final metaRaw = json['meta'];
    final ctxBreakdownRaw = json['context_breakdown'];
    return SessionUsageData(
      machineId: '${json['machine_id'] ?? ''}',
      agent: '${json['agent'] ?? ''}',
      sessionId: '${json['session_id'] ?? ''}',
      bucketMinutes: _asInt(json['bucket_minutes']),
      meta: metaRaw is Map
          ? UsageSessionMeta.fromJson(metaRaw.cast<String, dynamic>())
          : null,
      summary: sumRaw is Map
          ? UsageMetrics.fromJson(sumRaw.cast<String, dynamic>())
          : const UsageMetrics(),
      models: modelsRaw.map(UsageBreakdownGroup.fromJson).toList(),
      subagents: subRaw.map(SessionSubagentUsage.fromJson).toList(),
      series: seriesRaw.map(SessionUsagePoint.fromJson).toList(),
      contextTrace: traceRaw.map(SessionContextPoint.fromJson).toList(),
      contextBreakdown: ctxBreakdownRaw is Map
          ? SessionContextBreakdown.fromJson(
              ctxBreakdownRaw.cast<String, dynamic>(),
            )
          : null,
      cacheAnomalyCount: _asInt(json['cache_anomaly_count']),
    );
  }
}

/// 单次模型调用明细记录（GET /api/v2/usage/events）。
class UsageEventItem {
  const UsageEventItem({
    required this.dedupeKey,
    required this.machineId,
    this.machineName = '',
    required this.agent,
    required this.model,
    this.responseModel = '',
    this.thinkingLevel = '',
    this.sessionId = '',
    this.parentSessionId = '',
    this.sessionTitle = '',
    this.cwd = '',
    this.occurredAt,
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.reasoningTokens = 0,
    this.cacheWriteTokens = 0,
    this.cacheWrite1hTokens = 0,
    this.cacheHitTokens = 0,
    this.realUsage = 0,
    this.contextTokens = 0,
    this.effectiveOutput = 0,
    this.cacheHitRate,
    this.estimatedCostUsd,
    this.cacheSavedUsd,
    this.costSource = 'unpriced',
    this.priced = false,
    this.promptTier = 0,
    this.durationMs = 0,
    this.ttftMs = 0,
    this.streamingMs = 0,
    this.tps,
    this.tpsMode = '',
    this.bufferedTail = false,
    this.isTurnStart = false,
  });

  final String dedupeKey;
  final String machineId;
  final String machineName;
  final String agent;
  final String model;
  final String responseModel;
  final String thinkingLevel;
  final String sessionId;
  final String parentSessionId;
  final String sessionTitle;
  final String cwd;
  final DateTime? occurredAt;
  final int inputTokens;
  final int outputTokens;
  final int reasoningTokens;
  final int cacheWriteTokens;
  final int cacheWrite1hTokens;
  final int cacheHitTokens;
  final int realUsage;
  final int contextTokens;
  final int effectiveOutput;
  final double? cacheHitRate;
  final double? estimatedCostUsd;
  final double? cacheSavedUsd;
  final String costSource; // reported | estimated | unpriced
  final bool priced;
  final int promptTier; // 0 | 1 (>128k) | 2 (>200k)
  final int durationMs;
  final int ttftMs;
  final int streamingMs;
  final double? tps;
  final String tpsMode; // stream | whole | ''
  final bool bufferedTail;
  final bool isTurnStart;

  int get outputTotal => effectiveOutput > 0 ? effectiveOutput : (outputTokens + reasoningTokens);

  bool get hasResponseModel => responseModel.trim().isNotEmpty;

  bool get hasThinkingLevel => thinkingLevel.trim().isNotEmpty;

  bool get hasDistinctResponseModel =>
      hasResponseModel &&
      responseModel.trim().toLowerCase() != model.trim().toLowerCase();

  int get totalContextTokens =>
      contextTokens > 0 ? contextTokens : (inputTokens + cacheHitTokens + cacheWriteTokens);

  int get cacheWrite5mTokens =>
      cacheWriteTokens > cacheWrite1hTokens ? cacheWriteTokens - cacheWrite1hTokens : 0;

  String get displayMachine =>
      machineName.trim().isNotEmpty ? machineName.trim() : machineId;

  String get shortProject {
    final raw = cwd.trim();
    if (raw.isEmpty) return '';
    final parts =
        raw.replaceAll('\\', '/').split('/').where((e) => e.isNotEmpty).toList();
    if (parts.isEmpty) return raw;
    if (parts.length >= 2 && parts.last.length < 4) {
      return '${parts[parts.length - 2]}/${parts.last}';
    }
    return parts.last;
  }

  UsageMetrics toUsageMetrics() => UsageMetrics(
        inputTokens: inputTokens,
        outputTokens: outputTokens,
        reasoningTokens: reasoningTokens,
        cacheWriteTokens: cacheWriteTokens,
        cacheHitTokens: cacheHitTokens,
        realUsage: realUsage,
        cacheHitRate: cacheHitRate,
        estimatedCostUsd: estimatedCostUsd,
        cacheSavedUsd: cacheSavedUsd,
        eventCount: 1,
        priced: priced,
        avgTtftMs: ttftMs > 0 ? ttftMs : null,
        avgTps: tps,
        tpsMode: tpsMode,
        totalDurationMs: durationMs,
      );

  factory UsageEventItem.fromJson(Map<String, dynamic> json) {
    final inTok = _asInt(json['input_tokens']);
    final outTok = _asInt(json['output_tokens']);
    final reasonTok = _asInt(json['reasoning_tokens']);
    final cwTok = _asInt(json['cache_write_tokens']);
    final chTok = _asInt(json['cache_read_tokens'] ?? json['cache_hit_tokens']);
    final ctxTok = _asInt(json['context_tokens']);
    final effOut = _asInt(json['effective_output']);
    return UsageEventItem(
      dedupeKey: '${json['dedupe_key'] ?? ''}',
      machineId: '${json['machine_id'] ?? ''}',
      machineName: '${json['machine_name'] ?? ''}',
      agent: '${json['agent'] ?? ''}',
      model: '${json['model'] ?? ''}',
      responseModel: '${json['response_model'] ?? ''}'.trim(),
      thinkingLevel: '${json['thinking_level'] ?? ''}'.trim(),
      sessionId: '${json['session_id'] ?? ''}',
      parentSessionId: '${json['parent_session_id'] ?? ''}',
      sessionTitle: '${json['session_title'] ?? ''}',
      cwd: '${json['cwd'] ?? ''}',
      occurredAt: _parseTime(json['occurred_at_ms'] ?? json['occurred_at']),
      inputTokens: inTok,
      outputTokens: outTok,
      reasoningTokens: reasonTok,
      cacheWriteTokens: cwTok,
      cacheWrite1hTokens: _asInt(json['cache_write_1h_tokens']),
      cacheHitTokens: chTok,
      realUsage: _asInt(json['real_usage']),
      contextTokens: ctxTok > 0 ? ctxTok : (inTok + chTok + cwTok),
      effectiveOutput: effOut > 0 ? effOut : (outTok + reasonTok),
      cacheHitRate: _asDouble(json['cache_hit_rate']),
      estimatedCostUsd: _asDouble(json['estimated_cost_usd']),
      cacheSavedUsd: _asDouble(json['cache_saved_usd']),
      costSource: '${json['cost_source'] ?? 'unpriced'}',
      priced: json['priced'] == true,
      promptTier: _asInt(json['prompt_tier']),
      durationMs: _asInt(json['duration_ms']),
      ttftMs: _asInt(json['ttft_ms']),
      streamingMs: _asInt(json['streaming_ms']),
      tps: _asDouble(json['tps']),
      tpsMode: '${json['tps_mode'] ?? ''}',
      bufferedTail: json['buffered_tail'] == true,
      isTurnStart: json['is_turn_start'] == true,
    );
  }
}

/// 单次调用明细游标分页响应（GET /api/v2/usage/events）。
class UsageEventsPage {
  const UsageEventsPage({
    this.items = const [],
    this.limit = 50,
    this.hasMore = false,
    this.nextCursor = '',
    this.total,
    this.summary,
  });

  final List<UsageEventItem> items;
  final int limit;
  final bool hasMore;
  final String nextCursor;
  final int? total;
  final UsageMetrics? summary;

  factory UsageEventsPage.fromJson(Map<String, dynamic> json) {
    final raw =
        (json['items'] as List? ?? const []).cast<Map<String, dynamic>>();
    final sumRaw = json['summary'];
    final totalRaw = json['total'];
    return UsageEventsPage(
      items: raw.map(UsageEventItem.fromJson).toList(),
      limit: _asInt(json['limit']),
      hasMore: json['has_more'] == true,
      nextCursor: '${json['next_cursor'] ?? ''}',
      total: totalRaw == null ? null : _asInt(totalRaw),
      summary: sumRaw is Map
          ? UsageMetrics.fromJson(sumRaw.cast<String, dynamic>())
          : null,
    );
  }
}

/// 单个代理在监测端的本地安装与 Hook/插件接入状态（get_status_config / setup_status_hooks）。
class MonitorStatusAgentInfo {
  const MonitorStatusAgentInfo({
    required this.agent,
    this.paradigm = '',
    this.installed = false,
    this.hookInstalled = false,
    this.supportsHook = false,
    this.supportsConfirm = false,
    this.supportsDone = false,
    this.supportsSubagent = false,
    this.mode = 'auto',
    this.disabled = false,
    this.configPath = '',
    this.note = '',
    this.capabilities = const [],
  });

  final String agent;
  final String paradigm;
  final bool installed;
  final bool hookInstalled;
  final bool supportsHook;
  final bool supportsConfirm;
  final bool supportsDone;
  final bool supportsSubagent;
  final String mode;
  final bool disabled;
  final String configPath;
  final String note;
  final List<String> capabilities;

  factory MonitorStatusAgentInfo.fromJson(Map<String, dynamic> json) {
    final caps = (json['capabilities'] as List? ?? const [])
        .map((e) => '$e'.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    return MonitorStatusAgentInfo(
      agent: '${json['agent'] ?? ''}'.trim().toLowerCase(),
      paradigm: '${json['paradigm'] ?? ''}'.trim(),
      installed: json['installed'] == true,
      hookInstalled: json['hook_installed'] == true,
      supportsHook: json['supports_hook'] == true,
      supportsConfirm: json['supports_confirm'] == true,
      supportsDone: json['supports_done'] == true,
      supportsSubagent: json['supports_subagent'] == true,
      mode: '${json['mode'] ?? 'auto'}'.trim(),
      disabled: json['disabled'] == true,
      configPath: '${json['config_path'] ?? ''}'.trim(),
      note: '${json['note'] ?? ''}'.trim(),
      capabilities: caps,
    );
  }
}

/// 远程 Hook/插件安装或卸载单条结果。
class MonitorStatusOpResult {
  const MonitorStatusOpResult({
    required this.agent,
    this.action = '',
    this.ok = false,
    this.configPath = '',
    this.backupPath = '',
    this.message = '',
  });

  final String agent;
  final String action;
  final bool ok;
  final String configPath;
  final String backupPath;
  final String message;

  factory MonitorStatusOpResult.fromJson(Map<String, dynamic> json) {
    return MonitorStatusOpResult(
      agent: '${json['agent'] ?? ''}'.trim(),
      action: '${json['action'] ?? ''}'.trim(),
      ok: json['ok'] == true,
      configPath: '${json['config_path'] ?? ''}'.trim(),
      backupPath: '${json['backup_path'] ?? ''}'.trim(),
      message: '${json['message'] ?? ''}'.trim(),
    );
  }
}

/// 监测端状态监控配置与 26 代理接入快照。
class MonitorStatusConfig {
  const MonitorStatusConfig({
    this.version = '',
    this.os = '',
    this.arch = '',
    this.configPath = '',
    this.markersDir = '',
    this.statusDisabledAgents = const [],
    this.statusModes = const {},
    this.agents = const [],
    this.results = const [],
  });

  final String version;
  final String os;
  final String arch;
  final String configPath;
  final String markersDir;
  final List<String> statusDisabledAgents;
  final Map<String, String> statusModes;
  final List<MonitorStatusAgentInfo> agents;
  final List<MonitorStatusOpResult> results;

  factory MonitorStatusConfig.fromJson(Map<String, dynamic> json) {
    final disabled = (json['status_disabled_agents'] as List? ?? const [])
        .map((e) => '$e'.trim().toLowerCase())
        .where((e) => e.isNotEmpty)
        .toList();
    final modes = <String, String>{};
    final rawModes = json['status_modes'];
    if (rawModes is Map) {
      rawModes.forEach((k, v) {
        final key = '$k'.trim().toLowerCase();
        final val = '$v'.trim().toLowerCase();
        if (key.isNotEmpty && val.isNotEmpty) {
          modes[key] = val;
        }
      });
    }
    final agentsRaw =
        (json['agents'] as List? ?? const []).cast<Map<String, dynamic>>();
    final resultsRaw =
        (json['results'] as List? ?? const []).cast<Map<String, dynamic>>();
    return MonitorStatusConfig(
      version: '${json['version'] ?? ''}'.trim(),
      os: '${json['os'] ?? ''}'.trim(),
      arch: '${json['arch'] ?? ''}'.trim(),
      configPath: '${json['config_path'] ?? ''}'.trim(),
      markersDir: '${json['markers_dir'] ?? ''}'.trim(),
      statusDisabledAgents: disabled,
      statusModes: modes,
      agents: agentsRaw.map(MonitorStatusAgentInfo.fromJson).toList(),
      results: resultsRaw.map(MonitorStatusOpResult.fromJson).toList(),
    );
  }
}

/// 15 渠道订阅额度快照与本地诊断 10 态枚举（与 Rust `core_types::quota::QuotaStatus` 一一对齐）。
enum QuotaStatus {
  ok,
  stale,
  authExpired,
  rateLimited,
  unauthenticated,
  notInstalled,
  notLoggedIn,
  disabled,
  unavailable,
  error,
}

QuotaStatus quotaStatusFrom(String? raw) {
  switch ((raw ?? '').trim().toLowerCase()) {
    case 'ok':
      return QuotaStatus.ok;
    case 'stale':
      return QuotaStatus.stale;
    case 'auth_expired':
      return QuotaStatus.authExpired;
    case 'rate_limited':
      return QuotaStatus.rateLimited;
    case 'unauthenticated':
      return QuotaStatus.unauthenticated;
    case 'not_installed':
      return QuotaStatus.notInstalled;
    case 'not_logged_in':
      return QuotaStatus.notLoggedIn;
    case 'disabled':
      return QuotaStatus.disabled;
    case 'unavailable':
      return QuotaStatus.unavailable;
    default:
      return QuotaStatus.error;
  }
}

extension QuotaStatusX on QuotaStatus {
  String get apiValue => switch (this) {
        QuotaStatus.ok => 'ok',
        QuotaStatus.stale => 'stale',
        QuotaStatus.authExpired => 'auth_expired',
        QuotaStatus.rateLimited => 'rate_limited',
        QuotaStatus.unauthenticated => 'unauthenticated',
        QuotaStatus.notInstalled => 'not_installed',
        QuotaStatus.notLoggedIn => 'not_logged_in',
        QuotaStatus.disabled => 'disabled',
        QuotaStatus.unavailable => 'unavailable',
        QuotaStatus.error => 'error',
      };
}

/// 单个订阅限额窗口（5小时/周/月/点数）。
class QuotaBucket {
  const QuotaBucket({
    required this.id,
    required this.label,
    required this.window,
    this.group = '',
    this.windowMinutes = 0,
    this.remainingPct,
    this.usedPct,
    this.usedValue,
    this.limitValue,
    this.unit = '',
    this.resetsAt,
    this.resetText = '',
    this.idle = false,
  });

  final String id;
  final String group;
  final String label;
  final String window;
  final int windowMinutes;
  final double? remainingPct;
  final double? usedPct;
  final double? usedValue;
  final double? limitValue;
  final String unit;
  final DateTime? resetsAt;
  final String resetText;
  final bool idle;

  /// 统一剩余比例（0..100），兼容仅返回 usedPct 的数据源。
  double? get effectiveRemainingPct {
    if (remainingPct != null) return remainingPct!.clamp(0.0, 100.0);
    if (usedPct != null) return (100.0 - usedPct!).clamp(0.0, 100.0);
    return null;
  }

  /// 统一已用比例（0..100）。
  double? get effectiveUsedPct {
    if (usedPct != null) return usedPct!.clamp(0.0, 100.0);
    if (remainingPct != null) return (100.0 - remainingPct!).clamp(0.0, 100.0);
    return null;
  }

  /// 计算当前时刻在该窗口内线性“应剩余比例”刻度（0..1），无法计算时返回 null。
  double? expectedRemainingFraction(DateTime now) {
    if (windowMinutes <= 0 || resetsAt == null) return null;
    final leftSec = resetsAt!.difference(now).inSeconds;
    final totalSec = windowMinutes * 60;
    if (leftSec <= 0 || leftSec > totalSec) return null;
    return (leftSec / totalSec).clamp(0.0, 1.0);
  }

  String get windowTagZh {
    switch (window) {
      case '5h':
        return '5小时';
      case 'daily':
        return '每日';
      case 'weekly':
        return '每周';
      case 'monthly':
        return '每月';
      case 'credits':
        return '额度';
      default:
        return label.isNotEmpty ? label : '限额';
    }
  }

  factory QuotaBucket.fromJson(Map<String, dynamic> json) {
    return QuotaBucket(
      id: '${json['id'] ?? ''}'.trim(),
      group: '${json['group'] ?? ''}'.trim(),
      label: '${json['label'] ?? ''}'.trim(),
      window: '${json['window'] ?? 'other'}'.trim().toLowerCase(),
      windowMinutes: _asInt(json['window_minutes']),
      remainingPct: _asDouble(json['remaining_pct']),
      usedPct: _asDouble(json['used_pct']),
      usedValue: _asDouble(json['used_value']),
      limitValue: _asDouble(json['limit_value']),
      unit: '${json['unit'] ?? ''}'.trim(),
      resetsAt: _parseTime(json['resets_at_ms'] ?? json['resets_at']),
      resetText: '${json['reset_text'] ?? ''}'.trim(),
      idle: json['idle'] == true,
    );
  }
}

/// 单台机器上单个已登录代理的订阅额度快照。
class AgentQuotaSnapshot {
  const AgentQuotaSnapshot({
    required this.machineId,
    required this.agent,
    this.machineName = '',
    this.machineOnline = false,
    this.accountKey = 'default',
    this.accountLabel = '',
    this.planTier = '',
    this.source = '',
    this.status = 'ok',
    this.errorReason = '',
    this.buckets = const [],
    this.capturedAt,
    this.updatedAt,
  });

  final String machineId;
  final String machineName;
  final bool machineOnline;
  final String agent;
  final String accountKey;
  final String accountLabel;
  final String planTier;
  final String source;
  final String status;
  final String errorReason;
  final List<QuotaBucket> buckets;
  final DateTime? capturedAt;
  final DateTime? updatedAt;

  QuotaStatus get quotaStatus => quotaStatusFrom(status);

  bool get isHealthy => status == 'ok';
  bool get isAuthExpired => status == 'auth_expired';
  bool get isRateLimited => status == 'rate_limited';
  bool get isStale => status == 'stale' || !machineOnline;

  /// 非闲置窗口列表；如果全组均未消耗则回退返回全部窗口避免卡片空白。
  List<QuotaBucket> get activeBuckets {
    final active = buckets.where((b) => !b.idle).toList();
    return active.isNotEmpty ? active : buckets;
  }

  List<QuotaBucket> get idleBuckets {
    final active = buckets.where((b) => !b.idle).toList();
    if (active.isEmpty) return const [];
    return buckets.where((b) => b.idle).toList();
  }

  /// 该代理最紧张窗口的剩余百分比（用于低额度预警与排序）。
  double? get lowestRemainingPct {
    double? best;
    for (final b in activeBuckets) {
      final rem = b.effectiveRemainingPct;
      if (rem == null) continue;
      if (best == null || rem < best) {
        best = rem;
      }
    }
    return best;
  }

  factory AgentQuotaSnapshot.fromJson(Map<String, dynamic> json) {
    final rawBuckets =
        (json['buckets'] as List? ?? const []).cast<Map<String, dynamic>>();
    return AgentQuotaSnapshot(
      machineId: '${json['machine_id'] ?? ''}'.trim(),
      machineName: '${json['machine_name'] ?? ''}'.trim(),
      machineOnline: json['machine_online'] == true,
      agent: '${json['agent'] ?? ''}'.trim().toLowerCase(),
      accountKey: '${json['account_key'] ?? 'default'}'.trim(),
      accountLabel: '${json['account_label'] ?? ''}'.trim(),
      planTier: '${json['plan_tier'] ?? ''}'.trim(),
      source: '${json['source'] ?? ''}'.trim(),
      status: '${json['status'] ?? 'ok'}'.trim().toLowerCase(),
      errorReason:
          '${json['error_reason'] ?? json['error_message'] ?? ''}'.trim(),
      buckets: rawBuckets.map(QuotaBucket.fromJson).toList(),
      capturedAt: _parseTime(json['captured_at_ms'] ?? json['captured_at']),
      updatedAt: _parseTime(json['updated_at_ms'] ?? json['updated_at']),
    );
  }
}

/// 单台机器上单个代理的本地登录探测诊断。
class QuotaDiagnostic {
  const QuotaDiagnostic({
    required this.agent,
    this.installed = false,
    this.loggedIn = false,
    this.disabled = false,
    this.source = '',
    this.status = '',
    this.message = '',
  });

  final String agent;
  final bool installed;
  final bool loggedIn;
  final bool disabled;
  final String source;
  final String status;
  final String message;

  QuotaStatus get quotaStatus => quotaStatusFrom(status);

  factory QuotaDiagnostic.fromJson(Map<String, dynamic> json) {
    return QuotaDiagnostic(
      agent: '${json['agent'] ?? ''}'.trim().toLowerCase(),
      installed: json['installed'] == true,
      loggedIn: json['logged_in'] == true,
      disabled: json['disabled'] == true,
      source: '${json['source'] ?? ''}'.trim(),
      status: '${json['status'] ?? ''}'.trim().toLowerCase(),
      message: '${json['message'] ?? ''}'.trim(),
    );
  }
}

/// GET /api/v2/quotas 响应模型。
class QuotaListData {
  const QuotaListData({
    this.quotas = const [],
    this.diagnostics = const {},
  });

  final List<AgentQuotaSnapshot> quotas;
  final Map<String, List<QuotaDiagnostic>> diagnostics;

  factory QuotaListData.fromJson(Map<String, dynamic> json) {
    final rawQuotas =
        (json['quotas'] as List? ?? const []).cast<Map<String, dynamic>>();
    final diags = <String, List<QuotaDiagnostic>>{};
    final rawDiagMap = json['diagnostics'];
    if (rawDiagMap is Map) {
      rawDiagMap.forEach((k, v) {
        if (v is List) {
          diags['$k'] = v
              .whereType<Map>()
              .map((e) => QuotaDiagnostic.fromJson(e.cast<String, dynamic>()))
              .toList();
        }
      });
    }
    return QuotaListData(
      quotas: rawQuotas.map(AgentQuotaSnapshot.fromJson).toList(),
      diagnostics: diags,
    );
  }
}

/// 多台设备登录同一账号时的聚合展示项：取最新快照并保留全部来源设备列表。
class MergedAgentQuota {
  const MergedAgentQuota({
    required this.primary,
    required this.sources,
  });

  final AgentQuotaSnapshot primary;
  final List<AgentQuotaSnapshot> sources;

  List<String> get machineNames {
    final out = <String>[];
    final seen = <String>{};
    for (final s in sources) {
      final name = s.machineName.isNotEmpty ? s.machineName : s.machineId;
      if (name.isNotEmpty && seen.add(name)) {
        out.add(name);
      }
    }
    return out;
  }

  List<String> get machineIds {
    final out = <String>[];
    final seen = <String>{};
    for (final s in sources) {
      final id = s.machineId.trim();
      if (id.isNotEmpty && seen.add(id)) {
        out.add(id);
      }
    }
    return out;
  }

  /// 优先展示主快照的脱敏账号名，缺失时从同账号其他设备快照补齐。
  String get accountLabel {
    if (primary.accountLabel.isNotEmpty) return primary.accountLabel;
    for (final s in sources) {
      if (s.accountLabel.isNotEmpty) return s.accountLabel;
    }
    return '';
  }

  /// 优先展示主快照的套餐等级，缺失时从同账号其他设备快照补齐。
  String get planTier {
    if (primary.planTier.isNotEmpty) return primary.planTier;
    for (final s in sources) {
      if (s.planTier.isNotEmpty) return s.planTier;
    }
    return '';
  }

  /// 返回可用于远程刷新的在线来源设备快照（优先主快照）。
  AgentQuotaSnapshot? get onlineSource {
    if (primary.machineOnline) return primary;
    for (final s in sources) {
      if (s.machineOnline) return s;
    }
    return null;
  }
}

/// 单个订阅限额桶在当前周期内对应的本地监测用量与估算费用（来自 POST /api/v2/quotas/window-usage）。
class QuotaWindowBucketUsage {
  const QuotaWindowBucketUsage({
    required this.bucketId,
    this.windowStart,
    this.windowEnd,
    this.supported = false,
    this.realUsage = 0,
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.reasoningTokens = 0,
    this.cacheWriteTokens = 0,
    this.cacheHitTokens = 0,
    this.estimatedCostUsd,
    this.priced = false,
    this.eventCount = 0,
    this.accountMatched = false,
    this.fallbackMatched = false,
  });

  final String bucketId;
  final DateTime? windowStart;
  final DateTime? windowEnd;
  final bool supported;
  final int realUsage;
  final int inputTokens;
  final int outputTokens;
  final int reasoningTokens;
  final int cacheWriteTokens;
  final int cacheHitTokens;
  final double? estimatedCostUsd;
  final bool priced;
  final int eventCount;
  final bool accountMatched;
  final bool fallbackMatched;

  factory QuotaWindowBucketUsage.fromJson(Map<String, dynamic> json) {
    int parseInt(dynamic v) {
      if (v is num) return v.toInt();
      if (v is String) return int.tryParse(v.trim()) ?? 0;
      return 0;
    }

    double? parseOptDouble(dynamic v) {
      if (v is num) return v.toDouble();
      if (v is String) return double.tryParse(v.trim());
      return null;
    }

    return QuotaWindowBucketUsage(
      bucketId: '${json['bucket_id'] ?? ''}'.trim(),
      windowStart:
          _parseTime(json['window_start_ms'] ?? json['window_start'])?.toLocal(),
      windowEnd:
          _parseTime(json['window_end_ms'] ?? json['window_end'])?.toLocal(),
      supported: json['supported'] == true,
      realUsage: parseInt(json['real_usage']),
      inputTokens: parseInt(json['input_tokens']),
      outputTokens: parseInt(json['output_tokens']),
      reasoningTokens: parseInt(json['reasoning_tokens']),
      cacheWriteTokens: parseInt(json['cache_write_tokens']),
      cacheHitTokens:
          parseInt(json['cache_read_tokens'] ?? json['cache_hit_tokens']),
      estimatedCostUsd: parseOptDouble(json['estimated_cost_usd']),
      priced: json['priced'] == true,
      eventCount: parseInt(json['event_count']),
      accountMatched: json['account_matched'] == true,
      fallbackMatched: json['fallback_matched'] == true,
    );
  }
}

/// 将多设备快照按 (agent, accountKey) 合并去重（同一账号多机登录只展示最新一张卡）。
/// 若 accountKey 为 default，则按单台设备独立展示，避免误合不同账号。
List<MergedAgentQuota> mergeQuotasForDisplay(List<AgentQuotaSnapshot> raw) {
  final groups = <String, List<AgentQuotaSnapshot>>{};
  for (final q in raw) {
    final acc = q.accountKey.trim().toLowerCase();
    final key = (acc.isNotEmpty && acc != 'default')
        ? '${q.agent}|$acc'
        : '${q.agent}|${q.machineId}|default';
    groups.putIfAbsent(key, () => <AgentQuotaSnapshot>[]).add(q);
  }
  final out = <MergedAgentQuota>[];
  for (final list in groups.values) {
    list.sort((a, b) {
      // 优先健康且在线的最新快照。
      if (a.isHealthy != b.isHealthy) return a.isHealthy ? -1 : 1;
      if (a.machineOnline != b.machineOnline) return a.machineOnline ? -1 : 1;
      final ta = a.capturedAt ?? a.updatedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      final tb = b.capturedAt ?? b.updatedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      return tb.compareTo(ta);
    });
    out.add(MergedAgentQuota(primary: list.first, sources: list));
  }
  out.sort((a, b) {
    final cmp = a.primary.agent.compareTo(b.primary.agent);
    if (cmp != 0) return cmp;
    return a.primary.accountKey.compareTo(b.primary.accountKey);
  });
  return out;
}

/// 单条模型定价与目录元数据（来自 GET /api/v2/usage/pricing 或洞察响应）。
class ModelPriceInfo {
  const ModelPriceInfo({
    required this.modelId,
    this.displayName = '',
    this.provider = '',
    this.inputPerM = 0,
    this.outputPerM = 0,
    this.cacheReadPerM = 0,
    this.cacheWritePerM = 0,
    this.cacheWrite1hPerM = 0,
    this.longContextThreshold = 0,
    this.inputAbovePerM = 0,
    this.outputAbovePerM = 0,
    this.cacheReadAbovePerM = 0,
    this.cacheWriteAbovePerM = 0,
    this.contextWindow = 0,
    this.maxOutputTokens = 0,
    this.releasedAt = '',
    this.deprecationDate = '',
    this.capabilities = const [],
    this.source = '',
    this.updatedAt = '',
  });

  final String modelId;
  final String displayName;
  final String provider;
  final double inputPerM;
  final double outputPerM;
  final double cacheReadPerM;
  final double cacheWritePerM;
  final double cacheWrite1hPerM;
  final int longContextThreshold;
  final double inputAbovePerM;
  final double outputAbovePerM;
  final double cacheReadAbovePerM;
  final double cacheWriteAbovePerM;
  final int contextWindow;
  final int maxOutputTokens;
  final String releasedAt;
  final String deprecationDate;
  final List<String> capabilities;
  final String source;
  final String updatedAt;

  String get title => displayName.isNotEmpty ? displayName : modelId;

  bool get hasLongContextTier => longContextThreshold > 0 && inputAbovePerM > 0;

  /// 按当前模型定价重算一组真实词元消耗的假想账单（美元），用于「替代模型账单试算」。
  double estimateCostUsd(
    UsageMetrics metrics, {
    List<UsagePromptTierStat> tiers = const [],
    int cacheWrite1hTokens = 0,
  }) {
    if (tiers.isNotEmpty) {
      var sum = 0.0;
      for (final t in tiers) {
        sum += _estimateSingleTier(
          promptTier: t.tier,
          input: t.inputTokens,
          output: t.outputTokens + t.reasoningTokens,
          cacheRead: t.cacheHitTokens,
          cacheWrite: t.cacheWriteTokens,
          cacheWrite1h: t.cacheWrite1hTokens,
        );
      }
      return sum;
    }
    return _estimateSingleTier(
      promptTier: 0,
      input: metrics.inputTokens,
      output: metrics.outputTokens + metrics.reasoningTokens,
      cacheRead: metrics.cacheHitTokens,
      cacheWrite: metrics.cacheWriteTokens,
      cacheWrite1h: cacheWrite1hTokens,
    );
  }

  double _estimateSingleTier({
    required int promptTier,
    required int input,
    required int output,
    required int cacheRead,
    required int cacheWrite,
    required int cacheWrite1h,
  }) {
    final useAbove = longContextThreshold > 0 &&
        ((longContextThreshold <= 128000 && promptTier >= 1) ||
            (longContextThreshold <= 200000 && promptTier >= 2));
    final inRate = useAbove && inputAbovePerM > 0 ? inputAbovePerM : inputPerM;
    final outRate =
        useAbove && outputAbovePerM > 0 ? outputAbovePerM : outputPerM;
    final crRate = useAbove && cacheReadAbovePerM > 0
        ? cacheReadAbovePerM
        : cacheReadPerM;
    final cw5mRate = useAbove && cacheWriteAbovePerM > 0
        ? cacheWriteAbovePerM
        : (cacheWritePerM > 0 ? cacheWritePerM : inRate);
    var cw1hRate = cacheWrite1hPerM > 0 ? cacheWrite1hPerM : cw5mRate;
    if (useAbove &&
        cacheWrite1hPerM > 0 &&
        inputPerM > 0 &&
        inRate > inputPerM) {
      cw1hRate = cacheWrite1hPerM * (inRate / inputPerM);
    }
    final cw1h = cacheWrite1h.clamp(0, cacheWrite);
    final cw5m = cacheWrite - cw1h;
    return (input / 1e6) * inRate +
        (output / 1e6) * outRate +
        (cacheRead / 1e6) * crRate +
        (cw5m / 1e6) * cw5mRate +
        (cw1h / 1e6) * cw1hRate;
  }

  factory ModelPriceInfo.fromJson(Map<String, dynamic> json) {
    final rawCaps = (json['capabilities'] as List? ?? const [])
        .map((e) => '$e'.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    final updatedAtMs = _parseTime(json['updated_at_ms']);
    final updatedAtText = '${json['updated_at'] ?? ''}'.trim().isNotEmpty
        ? '${json['updated_at']}'.trim()
        : (updatedAtMs?.toUtc().toIso8601String() ?? '');
    return ModelPriceInfo(
      modelId: '${json['model_id'] ?? ''}'.trim(),
      displayName: '${json['display_name'] ?? ''}'.trim(),
      provider: '${json['provider'] ?? json['vendor'] ?? ''}'.trim(),
      inputPerM: _asDouble(json['input_per_mtok'] ?? json['input_per_m']) ?? 0,
      outputPerM:
          _asDouble(json['output_per_mtok'] ?? json['output_per_m']) ?? 0,
      cacheReadPerM:
          _asDouble(json['cache_read_per_mtok'] ?? json['cache_read_per_m']) ??
              0,
      cacheWritePerM: _asDouble(
            json['cache_write_per_mtok'] ?? json['cache_write_per_m'],
          ) ??
          0,
      cacheWrite1hPerM: _asDouble(
            json['cache_write_1h_per_mtok'] ?? json['cache_write_1h_per_m'],
          ) ??
          0,
      longContextThreshold: _asInt(
        json['long_ctx_threshold'] ?? json['above_threshold_tokens'],
      ),
      inputAbovePerM: _asDouble(
            json['input_above_per_mtok'] ?? json['input_above_per_m'],
          ) ??
          0,
      outputAbovePerM: _asDouble(
            json['output_above_per_mtok'] ?? json['output_above_per_m'],
          ) ??
          0,
      cacheReadAbovePerM: _asDouble(
            json['cache_read_above_per_mtok'] ?? json['cache_read_above_per_m'],
          ) ??
          0,
      cacheWriteAbovePerM: _asDouble(
            json['cache_write_above_per_mtok'] ??
                json['cache_write_above_per_m'],
          ) ??
          0,
      contextWindow: _asInt(json['context_window']),
      maxOutputTokens: _asInt(json['max_output_tokens']),
      releasedAt: '${json['released_at'] ?? ''}'.trim(),
      deprecationDate: '${json['deprecation_date'] ?? ''}'.trim(),
      capabilities: rawCaps,
      source: '${json['source'] ?? ''}'.trim(),
      updatedAt: updatedAtText,
    );
  }
}

/// 长上下文档位统计（常规 / >128k / >200k）。
class UsagePromptTierStat {
  const UsagePromptTierStat({
    required this.tier,
    required this.label,
    this.eventCount = 0,
    this.realUsage = 0,
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.reasoningTokens = 0,
    this.cacheWriteTokens = 0,
    this.cacheWrite1hTokens = 0,
    this.cacheHitTokens = 0,
    this.estimatedCostUsd,
  });

  final int tier;
  final String label;
  final int eventCount;
  final int realUsage;
  final int inputTokens;
  final int outputTokens;
  final int reasoningTokens;
  final int cacheWriteTokens;
  final int cacheWrite1hTokens;
  final int cacheHitTokens;
  final double? estimatedCostUsd;

  factory UsagePromptTierStat.fromJson(Map<String, dynamic> json) {
    return UsagePromptTierStat(
      tier: _asInt(json['tier']),
      label: '${json['label'] ?? ''}'.trim(),
      eventCount: _asInt(json['event_count']),
      realUsage: _asInt(json['real_usage']),
      inputTokens: _asInt(json['input_tokens']),
      outputTokens: _asInt(json['output_tokens']),
      reasoningTokens: _asInt(json['reasoning_tokens']),
      cacheWriteTokens: _asInt(json['cache_write_tokens']),
      cacheWrite1hTokens: _asInt(json['cache_write_1h_tokens']),
      cacheHitTokens:
          _asInt(json['cache_read_tokens'] ?? json['cache_hit_tokens']),
      estimatedCostUsd: _asDouble(json['estimated_cost_usd']),
    );
  }
}

/// 周期异动三因子归因（调用频次 / 单次平均词元 / 缓存命中率）。
class UsageMoverFactors {
  const UsageMoverFactors({
    this.eventsCurr = 0,
    this.eventsPrev = 0,
    this.eventsDeltaPct,
    this.tokensPerEventCurr = 0,
    this.tokensPerEventPrev = 0,
    this.tokensPerEventDeltaPct,
    this.cacheRateCurr,
    this.cacheRatePrev,
    this.cacheRateDeltaPP,
    this.costCurr,
    this.costPrev,
    this.costDeltaUsd,
    this.costDeltaPct,
    this.primaryDriver = '',
  });

  final int eventsCurr;
  final int eventsPrev;
  final double? eventsDeltaPct;
  final double tokensPerEventCurr;
  final double tokensPerEventPrev;
  final double? tokensPerEventDeltaPct;
  final double? cacheRateCurr;
  final double? cacheRatePrev;
  final double? cacheRateDeltaPP;
  final double? costCurr;
  final double? costPrev;
  final double? costDeltaUsd;
  final double? costDeltaPct;
  final String primaryDriver;

  factory UsageMoverFactors.fromJson(Map<String, dynamic> json) {
    return UsageMoverFactors(
      eventsCurr: _asInt(json['events_curr']),
      eventsPrev: _asInt(json['events_prev']),
      eventsDeltaPct: _asDouble(json['events_delta_pct']),
      tokensPerEventCurr: _asDouble(json['tokens_per_event_curr']) ?? 0,
      tokensPerEventPrev: _asDouble(json['tokens_per_event_prev']) ?? 0,
      tokensPerEventDeltaPct: _asDouble(json['tokens_per_event_delta_pct']),
      cacheRateCurr: _asDouble(json['cache_rate_curr']),
      cacheRatePrev: _asDouble(json['cache_rate_prev']),
      cacheRateDeltaPP: _asDouble(json['cache_rate_delta_pp']),
      costCurr: _asDouble(json['cost_curr']),
      costPrev: _asDouble(json['cost_prev']),
      costDeltaUsd: _asDouble(json['cost_delta_usd']),
      costDeltaPct: _asDouble(json['cost_delta_pct']),
      primaryDriver: '${json['primary_driver'] ?? ''}'.trim(),
    );
  }
}

/// 洞察抽屉附加字段（设备信息、子代理占比、缓存异常次数、异动归因等）。
class UsageInsightExtra {
  const UsageInsightExtra({
    this.machineId = '',
    this.machineName = '',
    this.platform = '',
    this.arch = '',
    this.version = '',
    this.online,
    this.lastSeen,
    this.projectPath = '',
    this.sessionCount = 0,
    this.activeDays = 0,
    this.avgSessionTurns = 0,
    this.avgSessionDurationSec = 0,
    this.subagentTokens = 0,
    this.subagentShare,
    this.cacheAnomalyCount = 0,
    this.maxContextTokens = 0,
    this.cacheWrite1hTokens = 0,
    this.weekday,
    this.hour,
    this.moverDim = '',
    this.moverFactors,
  });

  final String machineId;
  final String machineName;
  final String platform;
  final String arch;
  final String version;
  final bool? online;
  final DateTime? lastSeen;
  final String projectPath;
  final int sessionCount;
  final int activeDays;
  final double avgSessionTurns;
  final int avgSessionDurationSec;
  final int subagentTokens;
  final double? subagentShare;
  final int cacheAnomalyCount;
  final int maxContextTokens;
  final int cacheWrite1hTokens;
  final int? weekday;
  final int? hour;
  final String moverDim;
  final UsageMoverFactors? moverFactors;

  factory UsageInsightExtra.fromJson(Map<String, dynamic> json) {
    final rawFactors = json['mover_factors'];
    return UsageInsightExtra(
      machineId: '${json['machine_id'] ?? ''}'.trim(),
      machineName: '${json['machine_name'] ?? ''}'.trim(),
      platform: '${json['platform'] ?? ''}'.trim(),
      arch: '${json['arch'] ?? ''}'.trim(),
      version: '${json['version'] ?? ''}'.trim(),
      online: json['online'] is bool ? json['online'] as bool : null,
      lastSeen: _parseTime(json['last_seen_ms'] ?? json['last_seen']),
      projectPath: '${json['project_path'] ?? ''}'.trim(),
      sessionCount: _asInt(json['session_count']),
      activeDays: _asInt(json['active_days']),
      avgSessionTurns: _asDouble(json['avg_session_turns']) ?? 0,
      avgSessionDurationSec: _asInt(json['avg_session_duration_sec']),
      subagentTokens: _asInt(json['subagent_tokens']),
      subagentShare: _asDouble(json['subagent_share']),
      cacheAnomalyCount: _asInt(json['cache_anomaly_count']),
      maxContextTokens: _asInt(json['max_context_tokens']),
      cacheWrite1hTokens: _asInt(json['cache_write_1h_tokens']),
      weekday: json['weekday'] == null ? null : _asInt(json['weekday']),
      hour: json['hour'] == null ? null : _asInt(json['hour']),
      moverDim: '${json['mover_dim'] ?? ''}'.trim(),
      moverFactors: rawFactors is Map
          ? UsageMoverFactors.fromJson(rawFactors.cast<String, dynamic>())
          : null,
    );
  }
}

/// GET /api/v2/usage/insight 统一响应模型。
class UsageInsightData {
  const UsageInsightData({
    required this.kind,
    required this.key,
    required this.title,
    this.subtitle = '',
    this.from,
    this.to,
    this.summary = const UsageMetrics(),
    this.baselineSummary,
    this.trendGroupBy = 'day',
    this.trend = const [],
    this.previousTrend = const [],
    this.hourProfile = const [],
    this.weekdayProfile = const [],
    this.byModel = const [],
    this.byAgent = const [],
    this.byProject = const [],
    this.byMachine = const [],
    this.topSessions = const [],
    this.modelInfo,
    this.compareModels = const [],
    this.promptTiers = const [],
    this.extra,
  });

  final String kind;
  final String key;
  final String title;
  final String subtitle;
  final DateTime? from;
  final DateTime? to;
  final UsageMetrics summary;
  final UsageMetrics? baselineSummary;
  final String trendGroupBy;
  final List<UsageBreakdownGroup> trend;
  final List<UsageBreakdownGroup> previousTrend;
  final List<UsageBreakdownGroup> hourProfile;
  final List<UsageBreakdownGroup> weekdayProfile;
  final List<UsageBreakdownGroup> byModel;
  final List<UsageBreakdownGroup> byAgent;
  final List<UsageBreakdownGroup> byProject;
  final List<UsageBreakdownGroup> byMachine;
  final List<SessionHistoryItem> topSessions;
  final ModelPriceInfo? modelInfo;
  final List<ModelPriceInfo> compareModels;
  final List<UsagePromptTierStat> promptTiers;
  final UsageInsightExtra? extra;

  static List<UsageBreakdownGroup> _parseGroups(dynamic raw) {
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((e) => UsageBreakdownGroup.fromJson(e.cast<String, dynamic>()))
        .toList();
  }

  factory UsageInsightData.fromJson(Map<String, dynamic> json) {
    final rawSummary = json['summary'];
    final rawBase = json['baseline_summary'];
    final rawModelInfo = json['model_info'];
    final rawExtra = json['extra'];
    return UsageInsightData(
      kind: '${json['kind'] ?? ''}'.trim(),
      key: '${json['key'] ?? ''}'.trim(),
      title: '${json['title'] ?? ''}'.trim(),
      subtitle: '${json['subtitle'] ?? ''}'.trim(),
      from: _parseTime(json['from_ms'] ?? json['from']),
      to: _parseTime(json['to_ms'] ?? json['to']),
      summary: rawSummary is Map
          ? UsageMetrics.fromJson(rawSummary.cast<String, dynamic>())
          : const UsageMetrics(),
      baselineSummary: rawBase is Map
          ? UsageMetrics.fromJson(rawBase.cast<String, dynamic>())
          : null,
      trendGroupBy: '${json['trend_group_by'] ?? 'day'}'.trim(),
      trend: _parseGroups(json['trend']),
      previousTrend: _parseGroups(json['previous_trend']),
      hourProfile: _parseGroups(json['hour_profile']),
      weekdayProfile: _parseGroups(json['weekday_profile']),
      byModel: _parseGroups(json['by_model']),
      byAgent: _parseGroups(json['by_agent']),
      byProject: _parseGroups(json['by_project']),
      byMachine: _parseGroups(json['by_machine']),
      topSessions: (json['top_sessions'] as List? ?? const [])
          .whereType<Map>()
          .map((e) => SessionHistoryItem.fromJson(e.cast<String, dynamic>()))
          .toList(),
      modelInfo: rawModelInfo is Map
          ? ModelPriceInfo.fromJson(rawModelInfo.cast<String, dynamic>())
          : null,
      compareModels: (json['compare_models'] as List? ?? const [])
          .whereType<Map>()
          .map((e) => ModelPriceInfo.fromJson(e.cast<String, dynamic>()))
          .toList(),
      promptTiers: (json['prompt_tiers'] as List? ?? const [])
          .whereType<Map>()
          .map((e) => UsagePromptTierStat.fromJson(e.cast<String, dynamic>()))
          .toList(),
      extra: rawExtra is Map
          ? UsageInsightExtra.fromJson(rawExtra.cast<String, dynamic>())
          : null,
    );
  }
}

/// 趋势图堆叠拆解维度（按渠道 / 按模型 / 按项目 / 按设备）。
enum UsageTrendStackDimension {
  agent,
  model,
  project,
  machine;

  String get label => switch (this) {
        UsageTrendStackDimension.agent => '按渠道',
        UsageTrendStackDimension.model => '按模型',
        UsageTrendStackDimension.project => '按项目',
        UsageTrendStackDimension.machine => '按设备',
      };
}
