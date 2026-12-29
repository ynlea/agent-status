import 'dart:convert';

// 原生多设备 MCP 网关默认配置与协议常量（与 pkg/apitypes/mcp.go 保持完全一致）。
const kMCPDefaultListenHost = '127.0.0.1';
const kMCPDefaultListenPort = 18790;
const kMCPDefaultServerKey = 'qingya';
const kMCPDefaultToolNameBudget = 52;
const kMCPDefaultIdleStopMinutes = 10;
const kMCPDefaultSessionIdleMinutes = 30;
const kMCPDefaultCallIdleTimeoutSec = 300;
const kMCPDefaultCallLogRetentionDays = 30;
const kMCPDefaultIdleSleepSec = 600;
const kMCPDefaultManagedStartTimeoutSec = 30;
const kMCPDefaultManagedStopGraceSec = 5;
const kMCPDefaultManagedMaxRestarts = 3;
const kMCPDefaultDrainTimeoutSec = 15;

const kMCPMetaToolUseProject = 'qingya__use_project';
const kMCPMetaToolCallTool = 'qingya__call_tool';

const kMCPScopeGlobal = 'global';

const kMCPTransportStdio = 'stdio';
const kMCPTransportStreamableHTTP = 'streamable_http';
const kMCPTransportSSE = 'sse';

const kMCPShareScopeGlobal = 'global';
const kMCPShareScopeProject = 'project';
const kMCPShareScopeSession = 'session';

const kMCPSleepPolicyOnDemand = 'on_demand';
const kMCPSleepPolicyAlwaysOn = 'always_on';
const kMCPSleepPolicyManual = 'manual';

// 本地托管进程运行时（明确不含 Docker）。
const kMCPManagedRuntimeBinary = 'binary';
const kMCPManagedRuntimePython = 'python';
const kMCPManagedRuntimeNode = 'node';
const kMCPManagedRuntimeScript = 'script';

const kMCPLifecycleStopped = 'stopped';
const kMCPLifecycleStarting = 'starting';
const kMCPLifecycleRunning = 'running';
const kMCPLifecycleSleeping = 'sleeping';
const kMCPLifecycleStopping = 'stopping';
const kMCPLifecycleFailed = 'failed';

const kMCPUpstreamHealthRunning = 'running';
const kMCPUpstreamHealthReady = 'ready';
const kMCPUpstreamHealthUnprobed = 'unprobed';
const kMCPUpstreamHealthOffline = 'offline';
const kMCPUpstreamHealthDisabled = 'disabled';

const kMCPGatewayStateRunning = 'running';
const kMCPGatewayStateDisabled = 'disabled';
const kMCPGatewayStatePortConflict = 'port_conflict';
const kMCPGatewayStateError = 'error';
const kMCPGatewayStateDraining = 'draining';

const kMCPOverrideScopeDefault = 'default';
const kMCPOverrideScopeClient = 'client';
const kMCPOverrideSourceUpstream = 'upstream';
const kMCPOverrideSourceDefault = 'default';
const kMCPOverrideSourceClient = 'client';

const kMCPCallStatusOK = 'ok';
const kMCPCallStatusToolError = 'tool_error';
const kMCPCallStatusFailed = 'failed';
const kMCPCallStatusBlocked = 'blocked';
const kMCPCallStatusCancelled = 'cancelled';

const kMCPLiveCallPhaseStarted = 'started';
const kMCPLiveCallPhaseFinished = 'finished';

const kMCPSnapshotKindApply = 'apply';
const kMCPSnapshotKindPreRestore = 'pre_restore';
const kMCPSnapshotKindRemove = 'remove';

const kMCPImportTargetGlobal = 'global';
const kMCPImportTargetDeviceOverride = 'device_override';
const kMCPImportTargetProject = 'project';

const kMCPClientFormatJSON = 'json';
const kMCPClientFormatJSONC = 'jsonc';
const kMCPClientFormatTOML = 'toml';
const kMCPClientFormatYAML = 'yaml';

const kMCPImportConflictNone = 'none';
const kMCPImportConflictExistsGlobal = 'exists_global';
const kMCPImportConflictExistsDevice = 'exists_device';

/// 内置支持的 17 个预设客户端规范标识。
const kMCPPresetClientIds = <String>[
  'claude-code',
  'codex',
  'cursor',
  'antigravity',
  'windsurf',
  'vscode',
  'opencode',
  'gemini-cli',
  'kimi',
  'kiro-cli',
  'pi',
  'trae',
  'qoder',
  'zcode',
  'codebuddy',
  'workbuddy',
  'dsh',
];

const _kClientDisplayNames = <String, String>{
  'claude-code': 'Claude Code',
  'codex': 'Codex',
  'cursor': 'Cursor',
  'antigravity': 'Antigravity',
  'windsurf': 'Windsurf',
  'vscode': 'VS Code',
  'opencode': 'OpenCode',
  'gemini-cli': 'Gemini CLI',
  'kimi': 'Kimi CLI',
  'kiro-cli': 'Kiro CLI',
  'pi': 'Pi',
  'trae': 'Trae',
  'qoder': 'Qoder',
  'zcode': 'ZCode',
  'codebuddy': 'CodeBuddy',
  'workbuddy': 'WorkBuddy',
  'dsh': 'DSH',
};

String mcpClientDisplayName(String clientId) {
  final key = clientId.trim().toLowerCase();
  return _kClientDisplayNames[key] ?? (clientId.trim().isEmpty ? '未知客户端' : clientId);
}

String mcpServiceId(String scope, String upstreamId) {
  final sc = scope.trim().isEmpty ? kMCPScopeGlobal : scope.trim();
  return '$sc/${upstreamId.trim()}';
}

bool validMcpSlug(String raw) {
  final s = raw.trim();
  if (s.isEmpty || s.length > 64) return false;
  if (s == kMCPScopeGlobal || s == '__global__') return false;
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    final isAlphaNum = (c >= 97 && c <= 122) || (c >= 48 && c <= 57);
    if (i == 0 && !isAlphaNum) return false;
    if (!isAlphaNum && c != 45 && c != 95) return false;
  }
  return true;
}

String normalizeMcpTransport(String raw) {
  switch (raw.trim().toLowerCase()) {
    case 'stdio':
      return kMCPTransportStdio;
    case 'http':
    case 'streamable_http':
    case 'streamable-http':
    case 'streamablehttp':
      return kMCPTransportStreamableHTTP;
    case 'sse':
      return kMCPTransportSSE;
    default:
      return raw.trim().toLowerCase();
  }
}

String mcpTransportLabel(String transport) {
  switch (normalizeMcpTransport(transport)) {
    case kMCPTransportStdio:
      return 'stdio';
    case kMCPTransportStreamableHTTP:
      return 'HTTP';
    case kMCPTransportSSE:
      return 'SSE';
    default:
      return transport;
  }
}

String mcpGatewayStateLabel(String state) {
  switch (state.trim().toLowerCase()) {
    case kMCPGatewayStateRunning:
      return '运行中';
    case kMCPGatewayStateDisabled:
      return '已停用';
    case kMCPGatewayStatePortConflict:
      return '端口冲突';
    case kMCPGatewayStateDraining:
      return '平滑排空中';
    case kMCPGatewayStateError:
      return '异常';
    default:
      return state.isEmpty ? '未接入' : state;
  }
}

String mcpLifecycleStateLabel(String state) {
  switch (state.trim().toLowerCase()) {
    case kMCPLifecycleRunning:
      return '运行中';
    case kMCPLifecycleSleeping:
      return '已休眠';
    case kMCPLifecycleStarting:
      return '启动中';
    case kMCPLifecycleStopping:
      return '停止中';
    case kMCPLifecycleFailed:
      return '失败';
    case kMCPLifecycleStopped:
      return '已停止';
    default:
      return state.isEmpty ? '待命' : state;
  }
}

String mcpHealthLabel(String health) {
  switch (health.trim().toLowerCase()) {
    case kMCPUpstreamHealthRunning:
      return '运行中';
    case kMCPUpstreamHealthReady:
      return '就绪';
    case kMCPUpstreamHealthUnprobed:
      return '未探测';
    case kMCPUpstreamHealthOffline:
      return '离线';
    case kMCPUpstreamHealthDisabled:
      return '已停用';
    default:
      return health.isEmpty ? '未知' : health;
  }
}

String mcpCallStatusLabel(String status) {
  switch (status.trim().toLowerCase()) {
    case kMCPCallStatusOK:
      return '成功';
    case kMCPCallStatusToolError:
      return '工具错误';
    case kMCPCallStatusFailed:
      return '调用失败';
    case kMCPCallStatusBlocked:
      return '策略拦截';
    case kMCPCallStatusCancelled:
      return '已取消';
    default:
      return status.isEmpty ? '未知' : status;
  }
}

String mcpSleepPolicyLabel(String policy) {
  switch (policy.trim().toLowerCase()) {
    case kMCPSleepPolicyAlwaysOn:
      return '常驻运行';
    case kMCPSleepPolicyManual:
      return '手动启停';
    case kMCPSleepPolicyOnDemand:
    default:
      return '按需唤醒';
  }
}

String mcpShareScopeLabel(String scope) {
  switch (scope.trim().toLowerCase()) {
    case kMCPShareScopeGlobal:
      return '全局复用';
    case kMCPShareScopeProject:
      return '按项目复用';
    case kMCPShareScopeSession:
      return '按会话隔离';
    default:
      return scope;
  }
}

String formatMemoryBytes(int bytes, {String empty = '0 MB'}) {
  if (bytes <= 0) return empty;
  if (bytes < 1024) return '${bytes}B';
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(0)} KB';
  }
  final mb = bytes / (1024 * 1024);
  if (mb < 1024) {
    return '${mb >= 100 ? mb.toStringAsFixed(0) : mb.toStringAsFixed(1)} MB';
  }
  return '${(mb / 1024).toStringAsFixed(2)} GB';
}

// ---- 全局配置、模板、项目、设备覆写与加密密钥 ----

class MCPGatewaySettings {
  const MCPGatewaySettings({
    this.defaultServerKey = kMCPDefaultServerKey,
    this.defaultListenPort = kMCPDefaultListenPort,
    this.defaultEnabled = true,
    this.toolNameBudget = kMCPDefaultToolNameBudget,
    this.idleStopMinutes = kMCPDefaultIdleStopMinutes,
    this.sessionIdleMinutes = kMCPDefaultSessionIdleMinutes,
    this.callIdleTimeoutSec = kMCPDefaultCallIdleTimeoutSec,
    this.callLogRetentionDays = kMCPDefaultCallLogRetentionDays,
    this.recordCallPayloads = true,
    this.freezeSessionTools = true,
    this.drainTimeoutSec = kMCPDefaultDrainTimeoutSec,
    this.updatedAt,
  });

  final String defaultServerKey;
  final int defaultListenPort;
  final bool defaultEnabled;
  final int toolNameBudget;
  final int idleStopMinutes;
  final int sessionIdleMinutes;
  final int callIdleTimeoutSec;
  final int callLogRetentionDays;
  final bool recordCallPayloads;
  final bool freezeSessionTools;
  final int drainTimeoutSec;
  final DateTime? updatedAt;

  factory MCPGatewaySettings.fromJson(Map<String, dynamic> json) {
    return MCPGatewaySettings(
      defaultServerKey: _str(json['default_server_key'], kMCPDefaultServerKey),
      defaultListenPort:
          _int(json['default_listen_port'], kMCPDefaultListenPort),
      defaultEnabled: json['default_enabled'] is bool
          ? json['default_enabled'] as bool
          : true,
      toolNameBudget: _int(json['tool_name_budget'], kMCPDefaultToolNameBudget),
      idleStopMinutes:
          _int(json['idle_stop_minutes'], kMCPDefaultIdleStopMinutes),
      sessionIdleMinutes:
          _int(json['session_idle_minutes'], kMCPDefaultSessionIdleMinutes),
      callIdleTimeoutSec:
          _int(json['call_idle_timeout_sec'], kMCPDefaultCallIdleTimeoutSec),
      callLogRetentionDays: _int(
        json['call_log_retention_days'],
        kMCPDefaultCallLogRetentionDays,
      ),
      recordCallPayloads: json['record_call_payloads'] is bool
          ? json['record_call_payloads'] as bool
          : true,
      freezeSessionTools: json['freeze_session_tools'] is bool
          ? json['freeze_session_tools'] as bool
          : true,
      drainTimeoutSec:
          _int(json['drain_timeout_sec'], kMCPDefaultDrainTimeoutSec),
      updatedAt: _parseTime(json['updated_at_ms'] ?? json['updated_at']),
    );
  }

  Map<String, dynamic> toJson() => {
        'default_server_key': defaultServerKey,
        'default_listen_port': defaultListenPort,
        'default_enabled': defaultEnabled,
        'tool_name_budget': toolNameBudget,
        'idle_stop_minutes': idleStopMinutes,
        'session_idle_minutes': sessionIdleMinutes,
        'call_idle_timeout_sec': callIdleTimeoutSec,
        'call_log_retention_days': callLogRetentionDays,
        'record_call_payloads': recordCallPayloads,
        'freeze_session_tools': freezeSessionTools,
        'drain_timeout_sec': drainTimeoutSec,
        if (updatedAt != null)
          'updated_at_ms': updatedAt!.toUtc().millisecondsSinceEpoch,
      };

  MCPGatewaySettings copyWith({
    String? defaultServerKey,
    int? defaultListenPort,
    bool? defaultEnabled,
    int? toolNameBudget,
    int? idleStopMinutes,
    int? sessionIdleMinutes,
    int? callIdleTimeoutSec,
    int? callLogRetentionDays,
    bool? recordCallPayloads,
    bool? freezeSessionTools,
    int? drainTimeoutSec,
    DateTime? updatedAt,
  }) {
    return MCPGatewaySettings(
      defaultServerKey: defaultServerKey ?? this.defaultServerKey,
      defaultListenPort: defaultListenPort ?? this.defaultListenPort,
      defaultEnabled: defaultEnabled ?? this.defaultEnabled,
      toolNameBudget: toolNameBudget ?? this.toolNameBudget,
      idleStopMinutes: idleStopMinutes ?? this.idleStopMinutes,
      sessionIdleMinutes: sessionIdleMinutes ?? this.sessionIdleMinutes,
      callIdleTimeoutSec: callIdleTimeoutSec ?? this.callIdleTimeoutSec,
      callLogRetentionDays: callLogRetentionDays ?? this.callLogRetentionDays,
      recordCallPayloads: recordCallPayloads ?? this.recordCallPayloads,
      freezeSessionTools: freezeSessionTools ?? this.freezeSessionTools,
      drainTimeoutSec: drainTimeoutSec ?? this.drainTimeoutSec,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

class MCPToolFilterRules {
  const MCPToolFilterRules({
    this.allow = const [],
    this.deny = const [],
  });

  final List<String> allow;
  final List<String> deny;

  factory MCPToolFilterRules.fromJson(Map<String, dynamic> json) {
    return MCPToolFilterRules(
      allow: _strList(json['allow']),
      deny: _strList(json['deny']),
    );
  }

  Map<String, dynamic> toJson() => {
        if (allow.isNotEmpty) 'allow': allow,
        if (deny.isNotEmpty) 'deny': deny,
      };
}

/// 规范化 MCP 代理可见性规则中的客户端标识（与后端 NormalizeVisibilityAgentID 对齐）。
String normalizeMcpVisibilityAgentId(String raw) {
  final s = raw.trim().toLowerCase();
  if (s.isEmpty || s == 'unknown' || s == 'default') return 'unknown';
  final collapsed = s.replaceAll(RegExp(r'[\s_]+'), '-');
  return switch (collapsed) {
    'claude' || 'claude-code' || 'cc' => 'claude-code',
    'codex' || 'codex-mcp-client' || 'openai-codex' => 'codex',
    'cursor' ||
    'cursor-agent' ||
    'cursor-local' ||
    'cursor-cli' ||
    'cursor-vscode' =>
      'cursor',
    'antigravity' ||
    'antigravity-app' ||
    'antigravity-agent' ||
    'antigravity-cli' ||
    'antigravity-client' ||
    'agy' =>
      'antigravity',
    'windsurf' || 'windsurf-ide' || 'codeium-windsurf' => 'windsurf',
    'vscode' || 'vs-code' || 'visual-studio-code' => 'vscode',
    'opencode' || 'open-code' => 'opencode',
    'gemini' || 'gemini-cli' => 'gemini-cli',
    'kimi' || 'kimi-code' || 'kimi-cli' => 'kimi',
    'kiro' || 'kiro-cli' || 'kiro-ide' => 'kiro-cli',
    'pi' || 'pi-mcp-adapter' || 'pi-desktop' => 'pi',
    'trae' || 'trae-ide' || 'trae-cn' => 'trae',
    'qoder' || 'qoder-cli' || 'qodercli' || 'qoder-cn' => 'qoder',
    'zcode' || 'z-code' => 'zcode',
    'codebuddy' || 'code-buddy' || 'codebuddy-ai' || 'codebuddy-cli' =>
      'codebuddy',
    'workbuddy' ||
    'workbuddy-ai' ||
    'work-buddy' ||
    'workbuddyai' ||
    'workbuddy-intl' =>
      'workbuddy',
    'dsh' || 'deepseek-harness' || 'dsh-desktop' => 'dsh',
    _ => s,
  };
}

class MCPAgentVisibilityRules {
  const MCPAgentVisibilityRules({
    this.only = const [],
    this.deny = const [],
  });

  final List<String> only;
  final List<String> deny;

  bool get isEmpty => only.isEmpty && deny.isEmpty;

  /// 判断当前可见性规则是否允许目标代理看到该上游服务（与后端 IsVisibleToAgent 一致）。
  bool isVisibleTo(String clientId) {
    if (only.isEmpty && deny.isEmpty) return true;
    final target = normalizeMcpVisibilityAgentId(clientId);
    if (deny.isNotEmpty && target != 'unknown') {
      for (final entry in deny) {
        if (normalizeMcpVisibilityAgentId(entry) == target) {
          return false;
        }
      }
    }
    if (only.isEmpty) return true;
    if (target == 'unknown') return false;
    for (final entry in only) {
      if (normalizeMcpVisibilityAgentId(entry) == target) {
        return true;
      }
    }
    return false;
  }

  /// 生成针对单个代理开启或关闭可见性后的新规则，保证白名单与黑名单组合语义不漂移。
  MCPAgentVisibilityRules withAgentEnabled(String clientId, bool enabled) {
    final target = normalizeMcpVisibilityAgentId(clientId);
    if (target == 'unknown') return this;
    final nextOnly = List<String>.from(only);
    final nextDeny = List<String>.from(deny);

    if (enabled) {
      nextDeny.removeWhere((e) => normalizeMcpVisibilityAgentId(e) == target);
      if (nextOnly.isNotEmpty &&
          !nextOnly.any((e) => normalizeMcpVisibilityAgentId(e) == target)) {
        nextOnly.add(target);
      }
    } else {
      if (nextOnly.isNotEmpty) {
        final remaining = nextOnly
            .where((e) => normalizeMcpVisibilityAgentId(e) != target)
            .toList();
        if (remaining.isNotEmpty) {
          // 白名单中还有其他代理时直接移出当前代理，无需重复写入黑名单。
          nextOnly
            ..clear()
            ..addAll(remaining);
          nextDeny.removeWhere((e) => normalizeMcpVisibilityAgentId(e) == target);
        } else if (!nextDeny
            .any((e) => normalizeMcpVisibilityAgentId(e) == target)) {
          // 白名单仅含当前代理时不能清空 only（否则会变成全代理可见），改为加入 deny 屏蔽。
          nextDeny.add(target);
        }
      } else if (!nextDeny
          .any((e) => normalizeMcpVisibilityAgentId(e) == target)) {
        nextDeny.add(target);
      }
    }
    return MCPAgentVisibilityRules(only: nextOnly, deny: nextDeny);
  }

  MCPAgentVisibilityRules copyWith({
    List<String>? only,
    List<String>? deny,
  }) {
    return MCPAgentVisibilityRules(
      only: only ?? this.only,
      deny: deny ?? this.deny,
    );
  }

  factory MCPAgentVisibilityRules.fromJson(Map<String, dynamic> json) {
    return MCPAgentVisibilityRules(
      only: _strList(json['only']),
      deny: _strList(json['deny']),
    );
  }

  Map<String, dynamic> toJson() => {
        if (only.isNotEmpty) 'only': only,
        if (deny.isNotEmpty) 'deny': deny,
      };
}

class MCPManagedProcessConfig {
  const MCPManagedProcessConfig({
    this.enabled = false,
    this.runtime = '',
    this.command = '',
    this.args = const [],
    this.cwd = '',
    this.env = const {},
    this.readyUrl = '',
    this.startTimeoutSec = 0,
    this.stopGraceSec = 0,
    this.autoRestart,
    this.maxRestarts = 0,
  });

  final bool enabled;
  final String runtime;
  final String command;
  final List<String> args;
  final String cwd;
  final Map<String, String> env;
  final String readyUrl;
  final int startTimeoutSec;
  final int stopGraceSec;
  final bool? autoRestart;
  final int maxRestarts;

  factory MCPManagedProcessConfig.fromJson(Map<String, dynamic> json) {
    return MCPManagedProcessConfig(
      enabled: json['enabled'] == true,
      runtime: _str(json['runtime']),
      command: _str(json['command']),
      args: _strList(json['args']),
      cwd: _str(json['cwd']),
      env: _strMap(json['env']),
      readyUrl: _str(json['ready_url']),
      startTimeoutSec: _int(json['start_timeout_sec']),
      stopGraceSec: _int(json['stop_grace_sec']),
      autoRestart: json['auto_restart'] is bool
          ? json['auto_restart'] as bool
          : null,
      maxRestarts: _int(json['max_restarts']),
    );
  }

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        if (runtime.isNotEmpty) 'runtime': runtime,
        if (command.isNotEmpty) 'command': command,
        if (args.isNotEmpty) 'args': args,
        if (cwd.isNotEmpty) 'cwd': cwd,
        if (env.isNotEmpty) 'env': env,
        if (readyUrl.isNotEmpty) 'ready_url': readyUrl,
        if (startTimeoutSec > 0) 'start_timeout_sec': startTimeoutSec,
        if (stopGraceSec > 0) 'stop_grace_sec': stopGraceSec,
        if (autoRestart != null) 'auto_restart': autoRestart,
        if (maxRestarts > 0) 'max_restarts': maxRestarts,
      };

  MCPManagedProcessConfig copyWith({
    bool? enabled,
    String? runtime,
    String? command,
    List<String>? args,
    String? cwd,
    Map<String, String>? env,
    String? readyUrl,
    int? startTimeoutSec,
    int? stopGraceSec,
    bool? autoRestart,
    int? maxRestarts,
  }) {
    return MCPManagedProcessConfig(
      enabled: enabled ?? this.enabled,
      runtime: runtime ?? this.runtime,
      command: command ?? this.command,
      args: args ?? this.args,
      cwd: cwd ?? this.cwd,
      env: env ?? this.env,
      readyUrl: readyUrl ?? this.readyUrl,
      startTimeoutSec: startTimeoutSec ?? this.startTimeoutSec,
      stopGraceSec: stopGraceSec ?? this.stopGraceSec,
      autoRestart: autoRestart ?? this.autoRestart,
      maxRestarts: maxRestarts ?? this.maxRestarts,
    );
  }
}

class MCPUpstreamTemplate {
  const MCPUpstreamTemplate({
    required this.id,
    this.scope = kMCPScopeGlobal,
    this.title = '',
    this.description = '',
    this.icon = '',
    required this.transport,
    this.command = '',
    this.args = const [],
    this.env = const {},
    this.cwd = '',
    this.url = '',
    this.headers = const {},
    this.shareScope = '',
    this.tools = const MCPToolFilterRules(),
    this.agents = const MCPAgentVisibilityRules(),
    this.startupTimeoutSec = 0,
    this.enabled = true,
    this.sleepPolicy = '',
    this.idleSleepSec,
    this.managed,
    this.updatedAt,
  });

  final String id;
  final String scope;
  final String title;
  final String description;
  final String icon;
  final String transport;
  final String command;
  final List<String> args;
  final Map<String, String> env;
  final String cwd;
  final String url;
  final Map<String, String> headers;
  final String shareScope;
  final MCPToolFilterRules tools;
  final MCPAgentVisibilityRules agents;
  final int startupTimeoutSec;
  final bool enabled;
  final String sleepPolicy;
  final int? idleSleepSec;
  final MCPManagedProcessConfig? managed;
  final DateTime? updatedAt;

  String get serviceId => mcpServiceId(scope, id);
  String get displayTitle => title.trim().isNotEmpty ? title.trim() : id;
  bool get isRemote => normalizeMcpTransport(transport) != kMCPTransportStdio;

  String get effectiveShareScope {
    if (shareScope.trim().isNotEmpty) return shareScope.trim().toLowerCase();
    return normalizeMcpTransport(transport) == kMCPTransportStdio
        ? kMCPShareScopeSession
        : kMCPShareScopeGlobal;
  }

  int get effectiveIdleSleepSec {
    if (idleSleepSec != null) return idleSleepSec! < 0 ? 0 : idleSleepSec!;
    return kMCPDefaultIdleSleepSec;
  }

  factory MCPUpstreamTemplate.fromJson(Map<String, dynamic> json) {
    final rawTools = json['tools'];
    final rawAgents = json['agents'];
    final rawManaged = json['managed'];
    return MCPUpstreamTemplate(
      id: _str(json['id']),
      scope: _str(json['scope'], kMCPScopeGlobal),
      title: _str(json['title']),
      description: _str(json['description']),
      icon: _str(json['icon']),
      transport: normalizeMcpTransport(_str(json['transport'], kMCPTransportStdio)),
      command: _str(json['command']),
      args: _strList(json['args']),
      env: _strMap(json['env']),
      cwd: _str(json['cwd']),
      url: _str(json['url']),
      headers: _strMap(json['headers']),
      shareScope: _str(json['share_scope']),
      tools: rawTools is Map
          ? MCPToolFilterRules.fromJson(rawTools.cast<String, dynamic>())
          : const MCPToolFilterRules(),
      agents: rawAgents is Map
          ? MCPAgentVisibilityRules.fromJson(rawAgents.cast<String, dynamic>())
          : const MCPAgentVisibilityRules(),
      startupTimeoutSec: _int(json['startup_timeout_sec']),
      enabled: json['enabled'] is bool ? json['enabled'] as bool : true,
      sleepPolicy: _str(json['sleep_policy']),
      idleSleepSec: _nullableInt(json['idle_sleep_sec']),
      managed: rawManaged is Map
          ? MCPManagedProcessConfig.fromJson(rawManaged.cast<String, dynamic>())
          : null,
      updatedAt: _parseTime(json['updated_at_ms'] ?? json['updated_at']),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        if (scope.isNotEmpty) 'scope': scope,
        if (title.isNotEmpty) 'title': title,
        if (description.isNotEmpty) 'description': description,
        if (icon.isNotEmpty) 'icon': icon,
        'transport': normalizeMcpTransport(transport),
        if (command.isNotEmpty) 'command': command,
        if (args.isNotEmpty) 'args': args,
        if (env.isNotEmpty) 'env': env,
        if (cwd.isNotEmpty) 'cwd': cwd,
        if (url.isNotEmpty) 'url': url,
        if (headers.isNotEmpty) 'headers': headers,
        if (shareScope.isNotEmpty) 'share_scope': shareScope,
        if (tools.allow.isNotEmpty || tools.deny.isNotEmpty)
          'tools': tools.toJson(),
        if (!agents.isEmpty) 'agents': agents.toJson(),
        if (startupTimeoutSec > 0) 'startup_timeout_sec': startupTimeoutSec,
        'enabled': enabled,
        if (sleepPolicy.isNotEmpty) 'sleep_policy': sleepPolicy,
        if (idleSleepSec != null) 'idle_sleep_sec': idleSleepSec,
        if (managed != null && managed!.enabled) 'managed': managed!.toJson(),
        if (updatedAt != null)
          'updated_at_ms': updatedAt!.toUtc().millisecondsSinceEpoch,
      };

  MCPUpstreamTemplate copyWith({
    String? id,
    String? scope,
    String? title,
    String? description,
    String? icon,
    String? transport,
    String? command,
    List<String>? args,
    Map<String, String>? env,
    String? cwd,
    String? url,
    Map<String, String>? headers,
    String? shareScope,
    MCPToolFilterRules? tools,
    MCPAgentVisibilityRules? agents,
    int? startupTimeoutSec,
    bool? enabled,
    String? sleepPolicy,
    int? idleSleepSec,
    bool clearIdleSleepSec = false,
    MCPManagedProcessConfig? managed,
    bool clearManaged = false,
    DateTime? updatedAt,
  }) {
    return MCPUpstreamTemplate(
      id: id ?? this.id,
      scope: scope ?? this.scope,
      title: title ?? this.title,
      description: description ?? this.description,
      icon: icon ?? this.icon,
      transport: transport ?? this.transport,
      command: command ?? this.command,
      args: args ?? this.args,
      env: env ?? this.env,
      cwd: cwd ?? this.cwd,
      url: url ?? this.url,
      headers: headers ?? this.headers,
      shareScope: shareScope ?? this.shareScope,
      tools: tools ?? this.tools,
      agents: agents ?? this.agents,
      startupTimeoutSec: startupTimeoutSec ?? this.startupTimeoutSec,
      enabled: enabled ?? this.enabled,
      sleepPolicy: sleepPolicy ?? this.sleepPolicy,
      idleSleepSec:
          clearIdleSleepSec ? null : (idleSleepSec ?? this.idleSleepSec),
      managed: clearManaged ? null : (managed ?? this.managed),
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

class MCPProject {
  const MCPProject({
    required this.id,
    required this.name,
    this.description = '',
    this.note = '',
    this.color = '',
    this.disabledTools = const [],
    this.upstreams = const [],
    this.updatedAt,
  });

  final String id;
  final String name;
  final String description;
  final String note;
  final String color;
  final List<String> disabledTools;
  final List<MCPUpstreamTemplate> upstreams;
  final DateTime? updatedAt;

  factory MCPProject.fromJson(Map<String, dynamic> json) {
    final rawUpstreams = json['upstreams'];
    return MCPProject(
      id: _str(json['id']),
      name: _str(json['name']),
      description: _str(json['description']),
      note: _str(json['note']),
      color: _str(json['color']),
      disabledTools: _strList(json['disabled_tools']),
      upstreams: rawUpstreams is List
          ? [
              for (final item in rawUpstreams)
                if (item is Map)
                  MCPUpstreamTemplate.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
      updatedAt: _parseTime(json['updated_at_ms'] ?? json['updated_at']),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        if (description.isNotEmpty) 'description': description,
        if (note.isNotEmpty) 'note': note,
        if (color.isNotEmpty) 'color': color,
        if (disabledTools.isNotEmpty) 'disabled_tools': disabledTools,
        if (upstreams.isNotEmpty)
          'upstreams': [for (final u in upstreams) u.toJson()],
        if (updatedAt != null)
          'updated_at_ms': updatedAt!.toUtc().millisecondsSinceEpoch,
      };

  MCPProject copyWith({
    String? id,
    String? name,
    String? description,
    String? note,
    String? color,
    List<String>? disabledTools,
    List<MCPUpstreamTemplate>? upstreams,
    DateTime? updatedAt,
  }) {
    return MCPProject(
      id: id ?? this.id,
      name: name ?? this.name,
      description: description ?? this.description,
      note: note ?? this.note,
      color: color ?? this.color,
      disabledTools: disabledTools ?? this.disabledTools,
      upstreams: upstreams ?? this.upstreams,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

class MCPUpstreamOverride {
  const MCPUpstreamOverride({
    this.enabled,
    this.command,
    this.args,
    this.cwd,
    this.url,
    this.env = const {},
    this.unsetEnv = const [],
    this.headers = const {},
    this.unsetHeaders = const [],
    this.managedCommand,
    this.managedArgs,
    this.managedCwd,
    this.managedEnv = const {},
    this.managedReadyUrl,
    this.agentOverrides = const {},
  });

  final bool? enabled;
  final String? command;
  final List<String>? args;
  final String? cwd;
  final String? url;
  final Map<String, String> env;
  final List<String> unsetEnv;
  final Map<String, String> headers;
  final List<String> unsetHeaders;
  final String? managedCommand;
  final List<String>? managedArgs;
  final String? managedCwd;
  final Map<String, String> managedEnv;
  final String? managedReadyUrl;
  final Map<String, bool> agentOverrides;

  bool get isEmpty =>
      enabled == null &&
      command == null &&
      args == null &&
      cwd == null &&
      url == null &&
      env.isEmpty &&
      unsetEnv.isEmpty &&
      headers.isEmpty &&
      unsetHeaders.isEmpty &&
      managedCommand == null &&
      managedArgs == null &&
      managedCwd == null &&
      managedEnv.isEmpty &&
      managedReadyUrl == null &&
      agentOverrides.isEmpty;

  factory MCPUpstreamOverride.fromJson(Map<String, dynamic> json) {
    return MCPUpstreamOverride(
      enabled: json['enabled'] is bool ? json['enabled'] as bool : null,
      command: json['command'] is String ? json['command'] as String : null,
      args: json['args'] is List ? _strList(json['args']) : null,
      cwd: json['cwd'] is String ? json['cwd'] as String : null,
      url: json['url'] is String ? json['url'] as String : null,
      env: _strMap(json['env']),
      unsetEnv: _strList(json['unset_env']),
      headers: _strMap(json['headers']),
      unsetHeaders: _strList(json['unset_headers']),
      managedCommand: json['managed_command'] is String
          ? json['managed_command'] as String
          : null,
      managedArgs:
          json['managed_args'] is List ? _strList(json['managed_args']) : null,
      managedCwd: json['managed_cwd'] is String
          ? json['managed_cwd'] as String
          : null,
      managedEnv: _strMap(json['managed_env']),
      managedReadyUrl: json['managed_ready_url'] is String
          ? json['managed_ready_url'] as String
          : null,
      agentOverrides: _boolMap(json['agent_overrides']),
    );
  }

  Map<String, dynamic> toJson() => {
        if (enabled != null) 'enabled': enabled,
        if (command != null) 'command': command,
        if (args != null) 'args': args,
        if (cwd != null) 'cwd': cwd,
        if (url != null) 'url': url,
        if (env.isNotEmpty) 'env': env,
        if (unsetEnv.isNotEmpty) 'unset_env': unsetEnv,
        if (headers.isNotEmpty) 'headers': headers,
        if (unsetHeaders.isNotEmpty) 'unset_headers': unsetHeaders,
        if (managedCommand != null) 'managed_command': managedCommand,
        if (managedArgs != null) 'managed_args': managedArgs,
        if (managedCwd != null) 'managed_cwd': managedCwd,
        if (managedEnv.isNotEmpty) 'managed_env': managedEnv,
        if (managedReadyUrl != null) 'managed_ready_url': managedReadyUrl,
        if (agentOverrides.isNotEmpty) 'agent_overrides': agentOverrides,
      };

  MCPUpstreamOverride copyWith({
    bool? enabled,
    String? command,
    List<String>? args,
    String? cwd,
    String? url,
    Map<String, String>? env,
    List<String>? unsetEnv,
    Map<String, String>? headers,
    List<String>? unsetHeaders,
    String? managedCommand,
    List<String>? managedArgs,
    String? managedCwd,
    Map<String, String>? managedEnv,
    String? managedReadyUrl,
    Map<String, bool>? agentOverrides,
  }) {
    return MCPUpstreamOverride(
      enabled: enabled ?? this.enabled,
      command: command ?? this.command,
      args: args ?? this.args,
      cwd: cwd ?? this.cwd,
      url: url ?? this.url,
      env: env ?? this.env,
      unsetEnv: unsetEnv ?? this.unsetEnv,
      headers: headers ?? this.headers,
      unsetHeaders: unsetHeaders ?? this.unsetHeaders,
      managedCommand: managedCommand ?? this.managedCommand,
      managedArgs: managedArgs ?? this.managedArgs,
      managedCwd: managedCwd ?? this.managedCwd,
      managedEnv: managedEnv ?? this.managedEnv,
      managedReadyUrl: managedReadyUrl ?? this.managedReadyUrl,
      agentOverrides: agentOverrides ?? this.agentOverrides,
    );
  }
}

Map<String, bool> _boolMap(Object? raw) {
  if (raw is! Map) return const {};
  final out = <String, bool>{};
  raw.forEach((k, v) {
    final key = '$k'.trim().toLowerCase();
    if (key.isNotEmpty && v is bool) {
      out[key] = v;
    }
  });
  return out;
}

const String kMCPProxyModeSystem = 'system';
const String kMCPProxyModeCustom = 'custom';
const String kMCPProxyModeDirect = 'direct';

const String kMCPDefaultProxyTestUrl = 'https://mcp.context7.com';

/// 遮蔽代理地址中的用户名密码，避免明文凭据展示到界面。
String redactMcpProxyUrl(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return '';
  final uri = Uri.tryParse(s);
  if (uri == null || uri.userInfo.isEmpty) return s;
  final userParts = uri.userInfo.split(':');
  final maskedUser = userParts.length >= 2 && userParts.first.isNotEmpty
      ? '${userParts.first}:***'
      : '***';
  final hostPort = uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
  final path = uri.path;
  final query = uri.hasQuery ? '?${uri.query}' : '';
  return '${uri.scheme}://$maskedUser@$hostPort$path$query';
}

/// 将代理来源代码转为中文说明。
String mcpProxySourceLabel(String source) {
  switch (source.trim().toLowerCase()) {
    case 'env':
      return '环境变量';
    case 'windows_registry':
      return 'Windows 系统代理';
    case 'macos_scutil':
      return 'macOS 系统代理';
    case 'gnome_gsettings':
      return 'GNOME 系统代理';
    case 'kde_kioslaverc':
      return 'KDE 系统代理';
    case 'custom':
      return '自定义代理';
    case 'direct':
      return '直连';
    default:
      return '未设置';
  }
}

class MCPProxyConfig {
  const MCPProxyConfig({
    this.mode = kMCPProxyModeSystem,
    this.url = '',
    this.noProxy = '',
  });

  final String mode;
  final String url;
  final String noProxy;

  String get normalizedMode {
    switch (mode.trim().toLowerCase()) {
      case kMCPProxyModeCustom:
        return kMCPProxyModeCustom;
      case kMCPProxyModeDirect:
        return kMCPProxyModeDirect;
      default:
        return kMCPProxyModeSystem;
    }
  }

  factory MCPProxyConfig.fromJson(Map<String, dynamic> json) {
    return MCPProxyConfig(
      mode: _str(json['mode'], kMCPProxyModeSystem),
      url: _str(json['url']),
      noProxy: _str(json['no_proxy']),
    );
  }

  Map<String, dynamic> toJson() => {
        'mode': normalizedMode,
        if (url.trim().isNotEmpty) 'url': url.trim(),
        if (noProxy.trim().isNotEmpty) 'no_proxy': noProxy.trim(),
      };

  MCPProxyConfig copyWith({
    String? mode,
    String? url,
    String? noProxy,
  }) {
    return MCPProxyConfig(
      mode: mode ?? this.mode,
      url: url ?? this.url,
      noProxy: noProxy ?? this.noProxy,
    );
  }
}

class MCPDetectedProxyInfo {
  const MCPDetectedProxyInfo({
    this.detected = false,
    this.source = '',
    this.url = '',
    this.httpUrl = '',
    this.httpsUrl = '',
    this.socksUrl = '',
    this.noProxy = '',
  });

  final bool detected;
  final String source;
  final String url;
  final String httpUrl;
  final String httpsUrl;
  final String socksUrl;
  final String noProxy;

  factory MCPDetectedProxyInfo.fromJson(Map<String, dynamic> json) {
    return MCPDetectedProxyInfo(
      detected: json['detected'] == true,
      source: _str(json['source']),
      url: _str(json['url']),
      httpUrl: _str(json['http_url']),
      httpsUrl: _str(json['https_url']),
      socksUrl: _str(json['socks_url']),
      noProxy: _str(json['no_proxy']),
    );
  }
}

class MCPProxyTestResult {
  const MCPProxyTestResult({
    this.ok = false,
    this.mode = kMCPProxyModeSystem,
    this.targetUrl = kMCPDefaultProxyTestUrl,
    this.effectiveProxy = '',
    this.proxySource = '',
    this.statusCode = 0,
    this.latencyMs = 0,
    this.error = '',
    this.systemProxy = const MCPDetectedProxyInfo(),
  });

  final bool ok;
  final String mode;
  final String targetUrl;
  final String effectiveProxy;
  final String proxySource;
  final int statusCode;
  final int latencyMs;
  final String error;
  final MCPDetectedProxyInfo systemProxy;

  factory MCPProxyTestResult.fromJson(Map<String, dynamic> json) {
    final rawSys = json['system_proxy'];
    return MCPProxyTestResult(
      ok: json['ok'] == true,
      mode: _str(json['mode'], kMCPProxyModeSystem),
      targetUrl: _str(json['target_url'], kMCPDefaultProxyTestUrl),
      effectiveProxy: _str(json['effective_proxy']),
      proxySource: _str(json['proxy_source']),
      statusCode: _int(json['status_code']),
      latencyMs: _int(json['latency_ms']),
      error: _err(json['error']),
      systemProxy: rawSys is Map
          ? MCPDetectedProxyInfo.fromJson(rawSys.cast<String, dynamic>())
          : const MCPDetectedProxyInfo(),
    );
  }
}

class MCPDeviceOverride {
  const MCPDeviceOverride({
    required this.machineId,
    this.enabled,
    this.listenHost = '',
    this.listenPort,
    this.serverKey = '',
    this.proxy,
    this.projectRoots = const {},
    this.upstreamOverrides = const {},
    this.localUpstreams = const [],
    this.updatedAt,
  });

  final String machineId;
  final bool? enabled;
  final String listenHost;
  final int? listenPort;
  final String serverKey;
  final MCPProxyConfig? proxy;
  final Map<String, String> projectRoots;
  final Map<String, MCPUpstreamOverride> upstreamOverrides;
  final List<MCPUpstreamTemplate> localUpstreams;
  final DateTime? updatedAt;

  factory MCPDeviceOverride.fromJson(Map<String, dynamic> json) {
    final rawUpOv = json['upstream_overrides'];
    final overrides = <String, MCPUpstreamOverride>{};
    if (rawUpOv is Map) {
      rawUpOv.forEach((k, v) {
        if (v is Map) {
          overrides['$k'] =
              MCPUpstreamOverride.fromJson(v.cast<String, dynamic>());
        }
      });
    }
    final rawLocals = json['local_upstreams'];
    final rawProxy = json['proxy'];
    return MCPDeviceOverride(
      machineId: _str(json['machine_id']),
      enabled: json['enabled'] is bool ? json['enabled'] as bool : null,
      listenHost: _str(json['listen_host']),
      listenPort: _nullableInt(json['listen_port']),
      serverKey: _str(json['server_key']),
      proxy: rawProxy is Map
          ? MCPProxyConfig.fromJson(rawProxy.cast<String, dynamic>())
          : null,
      projectRoots: _strMap(json['project_roots']),
      upstreamOverrides: overrides,
      localUpstreams: rawLocals is List
          ? [
              for (final item in rawLocals)
                if (item is Map)
                  MCPUpstreamTemplate.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
      updatedAt: _parseTime(json['updated_at_ms'] ?? json['updated_at']),
    );
  }

  Map<String, dynamic> toJson() => {
        'machine_id': machineId,
        if (enabled != null) 'enabled': enabled,
        if (listenHost.isNotEmpty) 'listen_host': listenHost,
        if (listenPort != null) 'listen_port': listenPort,
        if (serverKey.isNotEmpty) 'server_key': serverKey,
        if (proxy != null) 'proxy': proxy!.toJson(),
        if (projectRoots.isNotEmpty) 'project_roots': projectRoots,
        if (upstreamOverrides.isNotEmpty)
          'upstream_overrides': {
            for (final e in upstreamOverrides.entries) e.key: e.value.toJson(),
          },
        if (localUpstreams.isNotEmpty)
          'local_upstreams': [for (final u in localUpstreams) u.toJson()],
        if (updatedAt != null)
          'updated_at_ms': updatedAt!.toUtc().millisecondsSinceEpoch,
      };

  MCPDeviceOverride copyWith({
    bool? enabled,
    bool clearEnabled = false,
    String? listenHost,
    int? listenPort,
    bool clearListenPort = false,
    String? serverKey,
    MCPProxyConfig? proxy,
    bool clearProxy = false,
    Map<String, String>? projectRoots,
    Map<String, MCPUpstreamOverride>? upstreamOverrides,
    List<MCPUpstreamTemplate>? localUpstreams,
    DateTime? updatedAt,
  }) {
    return MCPDeviceOverride(
      machineId: machineId,
      enabled: clearEnabled ? null : (enabled ?? this.enabled),
      listenHost: listenHost ?? this.listenHost,
      listenPort: clearListenPort ? null : (listenPort ?? this.listenPort),
      serverKey: serverKey ?? this.serverKey,
      proxy: clearProxy ? null : (proxy ?? this.proxy),
      projectRoots: projectRoots ?? this.projectRoots,
      upstreamOverrides: upstreamOverrides ?? this.upstreamOverrides,
      localUpstreams: localUpstreams ?? this.localUpstreams,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

class MCPSecretMeta {
  const MCPSecretMeta({
    required this.name,
    required this.scope,
    this.description = '',
    required this.maskedHint,
    this.hasValue = true,
    this.updatedAt,
  });

  final String name;
  final String scope;
  final String description;
  final String maskedHint;
  final bool hasValue;
  final DateTime? updatedAt;

  bool get isGlobal => scope.isEmpty || scope == kMCPScopeGlobal;

  factory MCPSecretMeta.fromJson(Map<String, dynamic> json) {
    return MCPSecretMeta(
      name: _str(json['name']),
      scope: _str(json['scope'], kMCPScopeGlobal),
      description: _str(json['description']),
      maskedHint: _str(json['masked_hint'], '····'),
      hasValue: json['has_value'] is bool ? json['has_value'] as bool : true,
      updatedAt: _parseTime(json['updated_at_ms'] ?? json['updated_at']),
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'scope': scope,
        if (description.isNotEmpty) 'description': description,
        'masked_hint': maskedHint,
        'has_value': hasValue,
        if (updatedAt != null)
          'updated_at_ms': updatedAt!.toUtc().millisecondsSinceEpoch,
      };
}

class MCPSecretUpsertRequest {
  const MCPSecretUpsertRequest({
    this.scope = kMCPScopeGlobal,
    this.description = '',
    required this.value,
  });

  final String scope;
  final String description;
  final String value;

  Map<String, dynamic> toJson() => {
        if (scope.isNotEmpty) 'scope': scope,
        if (description.isNotEmpty) 'description': description,
        'value': value,
      };
}

class MCPEntryToken {
  const MCPEntryToken({
    required this.id,
    required this.name,
    required this.tokenSuffix,
    this.token = '',
    this.agent = '',
    this.clientKind = '',
    this.color = '',
    this.machineId = '',
    this.isDefault = false,
    this.createdAt,
    this.updatedAt,
  });

  final String id;
  final String name;
  final String tokenSuffix;
  final String token;
  final String agent;
  final String clientKind;
  final String color;
  final String machineId;
  final bool isDefault;
  final DateTime? createdAt;
  final DateTime? updatedAt;

  factory MCPEntryToken.fromJson(Map<String, dynamic> json) {
    return MCPEntryToken(
      id: _str(json['id']),
      name: _str(json['name']),
      tokenSuffix: _str(json['token_suffix']),
      token: _str(json['token']),
      agent: _str(json['agent']),
      clientKind: _str(json['client_kind']),
      color: _str(json['color']),
      machineId: _str(json['machine_id']),
      isDefault: json['is_default'] == true,
      createdAt: _parseTime(json['created_at_ms'] ?? json['created_at']),
      updatedAt: _parseTime(json['updated_at_ms'] ?? json['updated_at']),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'token_suffix': tokenSuffix,
        if (token.isNotEmpty) 'token': token,
        if (agent.isNotEmpty) 'agent': agent,
        if (clientKind.isNotEmpty) 'client_kind': clientKind,
        if (color.isNotEmpty) 'color': color,
        if (machineId.isNotEmpty) 'machine_id': machineId,
        if (isDefault) 'is_default': isDefault,
        if (createdAt != null)
          'created_at_ms': createdAt!.toUtc().millisecondsSinceEpoch,
        if (updatedAt != null)
          'updated_at_ms': updatedAt!.toUtc().millisecondsSinceEpoch,
      };
}

class MCPEntryTokenUpsertRequest {
  const MCPEntryTokenUpsertRequest({
    required this.name,
    this.agent = '',
    this.clientKind = '',
    this.color = '',
    this.machineId = '',
  });

  final String name;
  final String agent;
  final String clientKind;
  final String color;
  final String machineId;

  Map<String, dynamic> toJson() => {
        'name': name,
        if (agent.isNotEmpty) 'agent': agent,
        if (clientKind.isNotEmpty) 'client_kind': clientKind,
        if (color.isNotEmpty) 'color': color,
        if (machineId.isNotEmpty) 'machine_id': machineId,
      };
}

class MCPToolOverride {
  const MCPToolOverride({
    required this.serviceId,
    required this.originalToolName,
    required this.scopeType,
    this.scopeId = '',
    this.aliasSuffix = '',
    this.description = '',
    this.updatedAt,
  });

  final String serviceId;
  final String originalToolName;
  final String scopeType;
  final String scopeId;
  final String aliasSuffix;
  final String description;
  final DateTime? updatedAt;

  factory MCPToolOverride.fromJson(Map<String, dynamic> json) {
    return MCPToolOverride(
      serviceId: _str(json['service_id']),
      originalToolName: _str(json['original_tool_name']),
      scopeType: _str(json['scope_type'], kMCPOverrideScopeDefault),
      scopeId: _str(json['scope_id']),
      aliasSuffix: _str(json['alias_suffix']),
      description: _str(json['description']),
      updatedAt: _parseTime(json['updated_at_ms'] ?? json['updated_at']),
    );
  }

  Map<String, dynamic> toJson() => {
        'service_id': serviceId,
        'original_tool_name': originalToolName,
        'scope_type': scopeType,
        if (scopeId.isNotEmpty) 'scope_id': scopeId,
        if (aliasSuffix.isNotEmpty) 'alias_suffix': aliasSuffix,
        if (description.isNotEmpty) 'description': description,
        if (updatedAt != null)
          'updated_at_ms': updatedAt!.toUtc().millisecondsSinceEpoch,
      };
}

class MCPConfigSnapshot {
  const MCPConfigSnapshot({
    this.version = 1,
    this.settings = const MCPGatewaySettings(),
    this.upstreams = const [],
    this.projects = const [],
    this.deviceOverrides = const [],
    this.entryTokens = const [],
    this.toolOverrides = const [],
    this.secrets = const [],
    this.updatedAt,
  });

  final int version;
  final MCPGatewaySettings settings;
  final List<MCPUpstreamTemplate> upstreams;
  final List<MCPProject> projects;
  final List<MCPDeviceOverride> deviceOverrides;
  final List<MCPEntryToken> entryTokens;
  final List<MCPToolOverride> toolOverrides;
  final List<MCPSecretMeta> secrets;
  final DateTime? updatedAt;

  factory MCPConfigSnapshot.fromJson(Map<String, dynamic> json) {
    final rawSettings = json['settings'];
    return MCPConfigSnapshot(
      version: _int(json['version'], 1),
      settings: rawSettings is Map
          ? MCPGatewaySettings.fromJson(rawSettings.cast<String, dynamic>())
          : const MCPGatewaySettings(),
      upstreams: _listMap(json['upstreams'], MCPUpstreamTemplate.fromJson),
      projects: _listMap(json['projects'], MCPProject.fromJson),
      deviceOverrides:
          _listMap(json['device_overrides'], MCPDeviceOverride.fromJson),
      entryTokens: _listMap(json['entry_tokens'], MCPEntryToken.fromJson),
      toolOverrides: _listMap(json['tool_overrides'], MCPToolOverride.fromJson),
      secrets: _listMap(json['secrets'], MCPSecretMeta.fromJson),
      updatedAt: _parseTime(json['updated_at_ms'] ?? json['updated_at']),
    );
  }

  MCPDeviceOverride? overrideFor(String machineId) {
    for (final o in deviceOverrides) {
      if (o.machineId == machineId) return o;
    }
    return null;
  }

  MCPConfigSnapshot copyWith({
    int? version,
    MCPGatewaySettings? settings,
    List<MCPUpstreamTemplate>? upstreams,
    List<MCPProject>? projects,
    List<MCPDeviceOverride>? deviceOverrides,
    List<MCPEntryToken>? entryTokens,
    List<MCPToolOverride>? toolOverrides,
    List<MCPSecretMeta>? secrets,
    DateTime? updatedAt,
  }) {
    return MCPConfigSnapshot(
      version: version ?? this.version,
      settings: settings ?? this.settings,
      upstreams: upstreams ?? this.upstreams,
      projects: projects ?? this.projects,
      deviceOverrides: deviceOverrides ?? this.deviceOverrides,
      entryTokens: entryTokens ?? this.entryTokens,
      toolOverrides: toolOverrides ?? this.toolOverrides,
      secrets: secrets ?? this.secrets,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

// ---- 运行态摘要、托管进程、工具目录与设备详情 ----

class MCPMachineSummary {
  const MCPMachineSummary({
    this.enabled = false,
    this.state = '',
    this.listenAddr = '',
    this.endpointUrl = '',
    this.serverKey = '',
    this.configVersion = 0,
    this.configHash = '',
    this.pendingSyncSessions = 0,
    this.activeSessions = 0,
    this.inFlightCalls = 0,
    this.upstreamCount = 0,
    this.runningUpstreams = 0,
    this.sleepingUpstreams = 0,
    this.failedUpstreams = 0,
    this.totalTools = 0,
    this.exposedTools = 0,
    this.estimatedTokens = 0,
    this.totalMemoryBytes = 0,
    this.lastError = '',
    this.updatedAt,
  });

  final bool enabled;
  final String state;
  final String listenAddr;
  final String endpointUrl;
  final String serverKey;
  final int configVersion;
  final String configHash;
  final int pendingSyncSessions;
  final int activeSessions;
  final int inFlightCalls;
  final int upstreamCount;
  final int runningUpstreams;
  final int sleepingUpstreams;
  final int failedUpstreams;
  final int totalTools;
  final int exposedTools;
  final int estimatedTokens;
  final int totalMemoryBytes;
  final String lastError;
  final DateTime? updatedAt;

  bool get isRunning => state == kMCPGatewayStateRunning;
  bool get hasPortConflict => state == kMCPGatewayStatePortConflict;
  bool get hasError =>
      state == kMCPGatewayStateError ||
      state == kMCPGatewayStatePortConflict ||
      lastError.isNotEmpty;

  factory MCPMachineSummary.fromJson(Map<String, dynamic> json) {
    return MCPMachineSummary(
      enabled: json['enabled'] == true,
      state: _str(json['state']),
      listenAddr: _str(json['listen_addr']),
      endpointUrl: _str(json['endpoint_url']),
      serverKey: _str(json['server_key']),
      configVersion: _int(json['config_version']),
      configHash: _str(json['config_hash']),
      pendingSyncSessions: _int(json['pending_sync_sessions']),
      activeSessions: _int(json['active_sessions']),
      inFlightCalls: _int(json['in_flight_calls']),
      upstreamCount: _int(json['upstream_count']),
      runningUpstreams: _int(json['running_upstreams']),
      sleepingUpstreams: _int(json['sleeping_upstreams']),
      failedUpstreams: _int(json['failed_upstreams']),
      totalTools: _int(json['total_tools']),
      exposedTools: _int(json['exposed_tools']),
      estimatedTokens: _int(json['estimated_tokens']),
      totalMemoryBytes: _int(json['total_memory_bytes']),
      lastError: _str(json['last_error']),
      updatedAt: _parseTime(json['updated_at_ms'] ?? json['updated_at']),
    );
  }

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'state': state,
        if (listenAddr.isNotEmpty) 'listen_addr': listenAddr,
        if (endpointUrl.isNotEmpty) 'endpoint_url': endpointUrl,
        if (serverKey.isNotEmpty) 'server_key': serverKey,
        if (configVersion > 0) 'config_version': configVersion,
        if (configHash.isNotEmpty) 'config_hash': configHash,
        if (pendingSyncSessions > 0)
          'pending_sync_sessions': pendingSyncSessions,
        if (activeSessions > 0) 'active_sessions': activeSessions,
        if (inFlightCalls > 0) 'in_flight_calls': inFlightCalls,
        if (upstreamCount > 0) 'upstream_count': upstreamCount,
        if (runningUpstreams > 0) 'running_upstreams': runningUpstreams,
        if (sleepingUpstreams > 0) 'sleeping_upstreams': sleepingUpstreams,
        if (failedUpstreams > 0) 'failed_upstreams': failedUpstreams,
        if (totalTools > 0) 'total_tools': totalTools,
        if (exposedTools > 0) 'exposed_tools': exposedTools,
        if (estimatedTokens > 0) 'estimated_tokens': estimatedTokens,
        if (totalMemoryBytes > 0) 'total_memory_bytes': totalMemoryBytes,
        if (lastError.isNotEmpty) 'last_error': lastError,
        if (updatedAt != null)
          'updated_at_ms': updatedAt!.toUtc().millisecondsSinceEpoch,
      };

  MCPMachineSummary copyWith({
    bool? enabled,
    String? state,
    String? listenAddr,
    String? endpointUrl,
    String? serverKey,
    int? configVersion,
    String? configHash,
    int? pendingSyncSessions,
    int? activeSessions,
    int? inFlightCalls,
    int? upstreamCount,
    int? runningUpstreams,
    int? sleepingUpstreams,
    int? failedUpstreams,
    int? totalTools,
    int? exposedTools,
    int? estimatedTokens,
    int? totalMemoryBytes,
    String? lastError,
    DateTime? updatedAt,
  }) {
    return MCPMachineSummary(
      enabled: enabled ?? this.enabled,
      state: state ?? this.state,
      listenAddr: listenAddr ?? this.listenAddr,
      endpointUrl: endpointUrl ?? this.endpointUrl,
      serverKey: serverKey ?? this.serverKey,
      configVersion: configVersion ?? this.configVersion,
      configHash: configHash ?? this.configHash,
      pendingSyncSessions: pendingSyncSessions ?? this.pendingSyncSessions,
      activeSessions: activeSessions ?? this.activeSessions,
      inFlightCalls: inFlightCalls ?? this.inFlightCalls,
      upstreamCount: upstreamCount ?? this.upstreamCount,
      runningUpstreams: runningUpstreams ?? this.runningUpstreams,
      sleepingUpstreams: sleepingUpstreams ?? this.sleepingUpstreams,
      failedUpstreams: failedUpstreams ?? this.failedUpstreams,
      totalTools: totalTools ?? this.totalTools,
      exposedTools: exposedTools ?? this.exposedTools,
      estimatedTokens: estimatedTokens ?? this.estimatedTokens,
      totalMemoryBytes: totalMemoryBytes ?? this.totalMemoryBytes,
      lastError: lastError ?? this.lastError,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is MCPMachineSummary &&
        other.enabled == enabled &&
        other.state == state &&
        other.listenAddr == listenAddr &&
        other.endpointUrl == endpointUrl &&
        other.serverKey == serverKey &&
        other.configVersion == configVersion &&
        other.configHash == configHash &&
        other.pendingSyncSessions == pendingSyncSessions &&
        other.activeSessions == activeSessions &&
        other.inFlightCalls == inFlightCalls &&
        other.upstreamCount == upstreamCount &&
        other.runningUpstreams == runningUpstreams &&
        other.sleepingUpstreams == sleepingUpstreams &&
        other.failedUpstreams == failedUpstreams &&
        other.totalTools == totalTools &&
        other.exposedTools == exposedTools &&
        other.estimatedTokens == estimatedTokens &&
        other.totalMemoryBytes == totalMemoryBytes &&
        other.lastError == lastError &&
        other.updatedAt == updatedAt;
  }

  @override
  int get hashCode => Object.hash(
        enabled,
        state,
        listenAddr,
        configVersion,
        pendingSyncSessions,
        activeSessions,
        inFlightCalls,
        runningUpstreams,
        sleepingUpstreams,
        failedUpstreams,
        exposedTools,
        estimatedTokens,
        totalMemoryBytes,
        lastError,
        updatedAt,
      );
}

class MCPManagedServiceStatus {
  const MCPManagedServiceStatus({
    this.state = '',
    this.managed = false,
    this.runtime = '',
    this.sleepPolicy = '',
    this.idleSleepSec = 0,
    this.pid = 0,
    this.memoryBytes = 0,
    this.lastActiveAt,
    this.startedAt,
    this.restartCount = 0,
    this.lastError = '',
  });

  final String state;
  final bool managed;
  final String runtime;
  final String sleepPolicy;
  final int idleSleepSec;
  final int pid;
  final int memoryBytes;
  final DateTime? lastActiveAt;
  final DateTime? startedAt;
  final int restartCount;
  final String lastError;

  factory MCPManagedServiceStatus.fromJson(Map<String, dynamic> json) {
    return MCPManagedServiceStatus(
      state: _str(json['state']),
      managed: json['managed'] == true,
      runtime: _str(json['runtime']),
      sleepPolicy: _str(json['sleep_policy']),
      idleSleepSec: _int(json['idle_sleep_sec']),
      pid: _int(json['pid']),
      memoryBytes: _int(json['memory_bytes']),
      lastActiveAt:
          _parseTime(json['last_active_at_ms'] ?? json['last_active_at']),
      startedAt: _parseTime(json['started_at_ms'] ?? json['started_at']),
      restartCount: _int(json['restart_count']),
      lastError: _str(json['last_error']),
    );
  }
}

class MCPUpstreamInstanceInfo {
  const MCPUpstreamInstanceInfo({
    required this.key,
    required this.shareScope,
    this.projectId = '',
    this.sessionId = '',
    required this.transport,
    this.pid = 0,
    this.memoryBytes = 0,
    this.inFlightCalls = 0,
    this.startedAt,
    this.lastActiveAt,
  });

  final String key;
  final String shareScope;
  final String projectId;
  final String sessionId;
  final String transport;
  final int pid;
  final int memoryBytes;
  final int inFlightCalls;
  final DateTime? startedAt;
  final DateTime? lastActiveAt;

  factory MCPUpstreamInstanceInfo.fromJson(Map<String, dynamic> json) {
    return MCPUpstreamInstanceInfo(
      key: _str(json['key']),
      shareScope: _str(json['share_scope']),
      projectId: _str(json['project_id']),
      sessionId: _str(json['session_id']),
      transport: _str(json['transport']),
      pid: _int(json['pid']),
      memoryBytes: _int(json['memory_bytes']),
      inFlightCalls: _int(json['in_flight_calls']),
      startedAt: _parseTime(json['started_at_ms'] ?? json['started_at']),
      lastActiveAt:
          _parseTime(json['last_active_at_ms'] ?? json['last_active_at']),
    );
  }
}

class MCPCatalogToolItem {
  const MCPCatalogToolItem({
    required this.originalName,
    required this.exposedName,
    required this.effectiveName,
    this.aliasSuffix = '',
    this.description = '',
    this.effectiveDescription = '',
    this.overrideSource = '',
    this.aliasSource = '',
    this.descriptionSource = '',
    this.estimatedTokens = 0,
    this.originalEstimatedTokens = 0,
    this.inputSchema,
    this.allowed = true,
    this.projectDisabled = false,
  });

  final String originalName;
  final String exposedName;
  final String effectiveName;
  final String aliasSuffix;
  final String description;
  final String effectiveDescription;
  final String overrideSource;
  final String aliasSource;
  final String descriptionSource;
  final int estimatedTokens;
  final int originalEstimatedTokens;
  final dynamic inputSchema;
  final bool allowed;
  final bool projectDisabled;

  int get savedTokens =>
      originalEstimatedTokens > estimatedTokens
          ? originalEstimatedTokens - estimatedTokens
          : 0;

  factory MCPCatalogToolItem.fromJson(Map<String, dynamic> json) {
    final orig = _str(json['original_name']);
    final exp = _str(json['exposed_name'], orig);
    return MCPCatalogToolItem(
      originalName: orig,
      exposedName: exp,
      effectiveName: _str(json['effective_name'], exp),
      aliasSuffix: _str(json['alias_suffix']),
      description: _str(json['description']),
      effectiveDescription:
          _str(json['effective_description'], _str(json['description'])),
      overrideSource: _str(json['override_source'], kMCPOverrideSourceUpstream),
      aliasSource: _str(json['alias_source'], kMCPOverrideSourceUpstream),
      descriptionSource:
          _str(json['description_source'], kMCPOverrideSourceUpstream),
      estimatedTokens: _int(json['estimated_tokens']),
      originalEstimatedTokens: _int(
        json['original_estimated_tokens'],
        _int(json['estimated_tokens']),
      ),
      inputSchema: json['input_schema'],
      allowed: json['allowed'] is bool ? json['allowed'] as bool : true,
      projectDisabled: json['project_disabled'] == true,
    );
  }
}

class MCPUpstreamRuntime {
  const MCPUpstreamRuntime({
    required this.serviceId,
    required this.scope,
    required this.upstreamId,
    this.title = '',
    required this.transport,
    this.shareScope = '',
    this.enabled = true,
    this.managed = false,
    this.localOnly = false,
    this.status = '',
    this.health = '',
    this.lifecycle = const MCPManagedServiceStatus(),
    this.exposedTools = 0,
    this.totalTools = 0,
    this.estimatedTokens = 0,
    this.originalEstimatedTokens = 0,
    this.runningInstances = 0,
    this.memoryBytes = 0,
    this.catalogFetchedAt,
    this.instructions = '',
    this.lastError = '',
    this.instances = const [],
    this.tools = const [],
  });

  final String serviceId;
  final String scope;
  final String upstreamId;
  final String title;
  final String transport;
  final String shareScope;
  final bool enabled;
  final bool managed;
  final bool localOnly;
  final String status;
  final String health;
  final MCPManagedServiceStatus lifecycle;
  final int exposedTools;
  final int totalTools;
  final int estimatedTokens;
  final int originalEstimatedTokens;
  final int runningInstances;
  final int memoryBytes;
  final DateTime? catalogFetchedAt;
  final String instructions;
  final String lastError;
  final List<MCPUpstreamInstanceInfo> instances;
  final List<MCPCatalogToolItem> tools;

  String get displayTitle => title.trim().isNotEmpty ? title.trim() : upstreamId;
  bool get supportsLifecycle =>
      managed || normalizeMcpTransport(transport) == kMCPTransportStdio;

  factory MCPUpstreamRuntime.fromJson(Map<String, dynamic> json) {
    final rawLc = json['lifecycle'];
    return MCPUpstreamRuntime(
      serviceId: _str(json['service_id']),
      scope: _str(json['scope'], kMCPScopeGlobal),
      upstreamId: _str(json['upstream_id']),
      title: _str(json['title']),
      transport: _str(json['transport']),
      shareScope: _str(json['share_scope']),
      enabled: json['enabled'] is bool ? json['enabled'] as bool : true,
      managed: json['managed'] == true,
      localOnly: json['local_only'] == true,
      status: _str(json['status']),
      health: _str(json['health']),
      lifecycle: rawLc is Map
          ? MCPManagedServiceStatus.fromJson(rawLc.cast<String, dynamic>())
          : const MCPManagedServiceStatus(),
      exposedTools: _int(json['exposed_tools']),
      totalTools: _int(json['total_tools']),
      estimatedTokens: _int(json['estimated_tokens']),
      originalEstimatedTokens: _int(json['original_estimated_tokens']),
      runningInstances: _int(json['running_instances']),
      memoryBytes: _int(json['memory_bytes']),
      catalogFetchedAt: _parseTime(
        json['catalog_fetched_at_ms'] ?? json['catalog_fetched_at'],
      ),
      instructions: _str(json['instructions']),
      lastError: _str(json['last_error']),
      instances: _listMap(json['instances'], MCPUpstreamInstanceInfo.fromJson),
      tools: _listMap(json['tools'], MCPCatalogToolItem.fromJson),
    );
  }
}

const String kMCPLinkConfidenceExact = 'exact';
const String kMCPLinkConfidenceInferred = 'inferred';

class MCPActiveSession {
  const MCPActiveSession({
    required this.sessionId,
    required this.clientName,
    this.clientKind = '',
    this.tokenName = '',
    this.tokenSuffix = '',
    this.color = '',
    this.projectId = '',
    this.autoMode = true,
    this.pendingSync = false,
    this.configVersion = 0,
    this.inFlightCalls = 0,
    this.toolCount = 0,
    this.connectedAt,
    this.lastActiveAt,
    this.agentSessionId = '',
    this.agentSessionName = '',
    this.agentSessionState = '',
    this.agentSlug = '',
    this.agentSessionCwd = '',
    this.linkConfidence = '',
  });

  final String sessionId;
  final String clientName;
  final String clientKind;
  final String tokenName;
  final String tokenSuffix;
  final String color;
  final String projectId;
  final bool autoMode;
  final bool pendingSync;
  final int configVersion;
  final int inFlightCalls;
  final int toolCount;
  final DateTime? connectedAt;
  final DateTime? lastActiveAt;
  final String agentSessionId;
  final String agentSessionName;
  final String agentSessionState;
  final String agentSlug;
  final String agentSessionCwd;
  final String linkConfidence;

  bool get hasLinkedAgentSession => agentSessionId.isNotEmpty;

  factory MCPActiveSession.fromJson(Map<String, dynamic> json) {
    return MCPActiveSession(
      sessionId: _str(json['session_id']),
      clientName: _str(json['client_name']),
      clientKind: _str(json['client_kind']),
      tokenName: _str(json['token_name']),
      tokenSuffix: _str(json['token_suffix']),
      color: _str(json['color']),
      projectId: _str(json['project_id']),
      autoMode: json['auto_mode'] is bool ? json['auto_mode'] as bool : true,
      pendingSync: json['pending_sync'] == true,
      configVersion: _int(json['config_version']),
      inFlightCalls: _int(json['in_flight_calls']),
      toolCount: _int(json['tool_count']),
      connectedAt:
          _parseTime(json['connected_at_ms'] ?? json['connected_at']),
      lastActiveAt:
          _parseTime(json['last_active_at_ms'] ?? json['last_active_at']),
      agentSessionId: _str(json['agent_session_id']),
      agentSessionName: _str(json['agent_session_name']),
      agentSessionState: _str(json['agent_session_state']),
      agentSlug: _str(json['agent_slug']),
      agentSessionCwd: _str(json['agent_session_cwd']),
      linkConfidence: _str(json['link_confidence']),
    );
  }
}

class MCPMachineOverviewItem {
  const MCPMachineOverviewItem({
    required this.machineId,
    required this.machineName,
    this.platform = '',
    this.online = false,
    this.summary = const MCPMachineSummary(),
  });

  final String machineId;
  final String machineName;
  final String platform;
  final bool online;
  final MCPMachineSummary summary;

  factory MCPMachineOverviewItem.fromJson(Map<String, dynamic> json) {
    final rawSum = json['summary'];
    return MCPMachineOverviewItem(
      machineId: _str(json['machine_id']),
      machineName: _str(json['machine_name'], _str(json['machine_id'])),
      platform: _str(json['platform']),
      online: json['online'] == true,
      summary: rawSum is Map
          ? MCPMachineSummary.fromJson(rawSum.cast<String, dynamic>())
          : const MCPMachineSummary(),
    );
  }

  MCPMachineOverviewItem copyWith({
    String? machineName,
    String? platform,
    bool? online,
    MCPMachineSummary? summary,
  }) {
    return MCPMachineOverviewItem(
      machineId: machineId,
      machineName: machineName ?? this.machineName,
      platform: platform ?? this.platform,
      online: online ?? this.online,
      summary: summary ?? this.summary,
    );
  }
}

class MCPMachinesOverviewResponse {
  const MCPMachinesOverviewResponse({
    this.configVersion = 1,
    this.machines = const [],
  });

  final int configVersion;
  final List<MCPMachineOverviewItem> machines;

  factory MCPMachinesOverviewResponse.fromJson(Map<String, dynamic> json) {
    return MCPMachinesOverviewResponse(
      configVersion: _int(json['config_version'], 1),
      machines: _listMap(json['machines'], MCPMachineOverviewItem.fromJson),
    );
  }
}

class MCPMachineDetailResponse {
  const MCPMachineDetailResponse({
    required this.machineId,
    this.machineName = '',
    this.platform = '',
    this.online = false,
    this.configVersion = 1,
    this.summary = const MCPMachineSummary(),
    required this.override,
    this.upstreams = const [],
    this.activeSessions = const [],
    this.clientStatuses = const [],
    this.updatedAt,
  });

  final String machineId;
  final String machineName;
  final String platform;
  final bool online;
  final int configVersion;
  final MCPMachineSummary summary;
  final MCPDeviceOverride override;
  final List<MCPUpstreamRuntime> upstreams;
  final List<MCPActiveSession> activeSessions;
  final List<MCPClientSetupStatus> clientStatuses;
  final DateTime? updatedAt;

  factory MCPMachineDetailResponse.fromJson(Map<String, dynamic> json) {
    final mid = _str(json['machine_id']);
    final rawSum = json['summary'];
    final rawOv = json['device_override'] ?? json['override'];
    return MCPMachineDetailResponse(
      machineId: mid,
      machineName: _str(json['machine_name'], mid),
      platform: _str(json['platform']),
      online: json['online'] == true,
      configVersion: _int(json['config_version'], 1),
      summary: rawSum is Map
          ? MCPMachineSummary.fromJson(rawSum.cast<String, dynamic>())
          : const MCPMachineSummary(),
      override: rawOv is Map
          ? MCPDeviceOverride.fromJson(rawOv.cast<String, dynamic>())
          : MCPDeviceOverride(machineId: mid),
      upstreams: _listMap(json['upstreams'], MCPUpstreamRuntime.fromJson),
      activeSessions:
          _listMap(json['active_sessions'], MCPActiveSession.fromJson),
      clientStatuses:
          _listMap(json['client_statuses'], MCPClientSetupStatus.fromJson),
      updatedAt: _parseTime(json['updated_at_ms'] ?? json['updated_at']),
    );
  }

  MCPMachineDetailResponse copyWith({
    String? machineName,
    String? platform,
    bool? online,
    MCPMachineSummary? summary,
    MCPDeviceOverride? override,
    List<MCPUpstreamRuntime>? upstreams,
    List<MCPActiveSession>? activeSessions,
    List<MCPClientSetupStatus>? clientStatuses,
    int? configVersion,
    DateTime? updatedAt,
  }) {
    return MCPMachineDetailResponse(
      machineId: machineId,
      machineName: machineName ?? this.machineName,
      platform: platform ?? this.platform,
      online: online ?? this.online,
      configVersion: configVersion ?? this.configVersion,
      summary: summary ?? this.summary,
      override: override ?? this.override,
      upstreams: upstreams ?? this.upstreams,
      activeSessions: activeSessions ?? this.activeSessions,
      clientStatuses: clientStatuses ?? this.clientStatuses,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

// ---- 可观测性：紧凑调用摘要、脱敏详情、统计分析、试跑与日志 ----

class MCPCallSummary {
  const MCPCallSummary({
    required this.callId,
    required this.machineId,
    this.machineName = '',
    this.sessionId = '',
    this.agentSessionId = '',
    this.clientName = '',
    this.clientKind = '',
    this.tokenName = '',
    this.projectId = '',
    required this.upstreamId,
    required this.serviceId,
    required this.toolName,
    this.originalToolName = '',
    required this.status,
    this.durationMs = 0,
    this.errorSummary = '',
    this.hasDetail = false,
    this.requestBytes = 0,
    this.responseBytes = 0,
    this.occurredAt,
  });

  final String callId;
  final String machineId;
  final String machineName;
  final String sessionId;
  final String agentSessionId;
  final String clientName;
  final String clientKind;
  final String tokenName;
  final String projectId;
  final String upstreamId;
  final String serviceId;
  final String toolName;
  final String originalToolName;
  final String status;
  final int durationMs;
  final String errorSummary;
  final bool hasDetail;
  final int requestBytes;
  final int responseBytes;
  final DateTime? occurredAt;

  factory MCPCallSummary.fromJson(Map<String, dynamic> json) {
    return MCPCallSummary(
      callId: _str(json['call_id']),
      machineId: _str(json['machine_id']),
      machineName: _str(json['machine_name']),
      sessionId: _str(json['session_id']),
      agentSessionId: _str(json['agent_session_id']),
      clientName: _str(json['client_name']),
      clientKind: _str(json['client_kind']),
      tokenName: _str(json['token_name']),
      projectId: _str(json['project_id']),
      upstreamId: _str(json['upstream_id']),
      serviceId: _str(json['service_id']),
      toolName: _str(json['tool_name']),
      originalToolName: _str(json['original_tool_name']),
      status: _str(json['status']),
      durationMs: _int(json['duration_ms']),
      errorSummary: _str(json['error_summary']),
      hasDetail: json['has_detail'] == true,
      requestBytes: _int(json['request_bytes']),
      responseBytes: _int(json['response_bytes']),
      occurredAt: _parseTime(json['occurred_at_ms'] ?? json['occurred_at']),
    );
  }
}

class MCPCallDetail {
  const MCPCallDetail({
    required this.summary,
    this.requestJson = '',
    this.responseJson = '',
    this.requestTruncated = false,
    this.responseTruncated = false,
    this.redacted = true,
  });

  final MCPCallSummary summary;
  final String requestJson;
  final String responseJson;
  final bool requestTruncated;
  final bool responseTruncated;
  final bool redacted;

  factory MCPCallDetail.fromJson(Map<String, dynamic> json) {
    return MCPCallDetail(
      summary: MCPCallSummary.fromJson(json),
      requestJson: _str(json['request_json']),
      responseJson: _str(json['response_json']),
      requestTruncated: json['request_truncated'] == true,
      responseTruncated: json['response_truncated'] == true,
      redacted: json['redacted'] is bool ? json['redacted'] as bool : true,
    );
  }
}

class MCPCallStatusCounts {
  const MCPCallStatusCounts({
    this.all = 0,
    this.ok = 0,
    this.toolError = 0,
    this.failed = 0,
    this.blocked = 0,
    this.cancelled = 0,
  });

  final int all;
  final int ok;
  final int toolError;
  final int failed;
  final int blocked;
  final int cancelled;

  int get errorTotal => toolError + failed;
  double get errorRate => all > 0 ? errorTotal / all : 0.0;

  factory MCPCallStatusCounts.fromJson(Map<String, dynamic> json) {
    return MCPCallStatusCounts(
      all: _int(json['all']),
      ok: _int(json['ok']),
      toolError: _int(json['tool_error']),
      failed: _int(json['failed']),
      blocked: _int(json['blocked']),
      cancelled: _int(json['cancelled']),
    );
  }
}

class MCPCallsListResponse {
  const MCPCallsListResponse({
    this.items = const [],
    this.total = 0,
    this.limit = 50,
    this.offset = 0,
    this.hasMore = false,
    this.nextCursor = '',
    this.counts = const MCPCallStatusCounts(),
  });

  final List<MCPCallSummary> items;
  final int total;
  final int limit;
  final int offset;
  final bool hasMore;
  final String nextCursor;
  final MCPCallStatusCounts counts;

  factory MCPCallsListResponse.fromJson(Map<String, dynamic> json) {
    final rawCounts = json['counts'];
    return MCPCallsListResponse(
      items: _listMap(json['items'], MCPCallSummary.fromJson),
      total: _int(json['total']),
      limit: _int(json['limit'], 50),
      offset: _int(json['offset']),
      hasMore: json['has_more'] == true,
      nextCursor: _str(json['next_cursor']),
      counts: rawCounts is Map
          ? MCPCallStatusCounts.fromJson(rawCounts.cast<String, dynamic>())
          : const MCPCallStatusCounts(),
    );
  }
}

class MCPAnalyticsGroup {
  const MCPAnalyticsGroup({
    required this.key,
    this.label = '',
    this.upstreamId = '',
    this.callCount = 0,
    this.okCount = 0,
    this.errorCount = 0,
    this.blockedCount = 0,
    this.errorRate = 0.0,
    this.avgDurationMs = 0,
    this.p95DurationMs = 0,
    this.totalDurationMs = 0,
  });

  final String key;
  final String label;
  final String upstreamId;
  final int callCount;
  final int okCount;
  final int errorCount;
  final int blockedCount;
  final double errorRate;
  final int avgDurationMs;
  final int p95DurationMs;
  final int totalDurationMs;

  String get displayLabel => label.trim().isNotEmpty ? label.trim() : key;

  factory MCPAnalyticsGroup.fromJson(Map<String, dynamic> json) {
    return MCPAnalyticsGroup(
      key: _str(json['key']),
      label: _str(json['label']),
      upstreamId: _str(json['upstream_id']),
      callCount: _int(json['call_count']),
      okCount: _int(json['ok_count']),
      errorCount: _int(json['error_count']),
      blockedCount: _int(json['blocked_count']),
      errorRate: _double(json['error_rate']),
      avgDurationMs: _int(json['avg_duration_ms']),
      p95DurationMs: _int(json['p95_duration_ms']),
      totalDurationMs: _int(json['total_duration_ms']),
    );
  }
}

class MCPAnalyticsResponse {
  const MCPAnalyticsResponse({
    this.from,
    this.to,
    this.groupBy = 'tool',
    this.counts = const MCPCallStatusCounts(),
    this.avgDurationMs = 0,
    this.groups = const [],
  });

  final DateTime? from;
  final DateTime? to;
  final String groupBy;
  final MCPCallStatusCounts counts;
  final int avgDurationMs;
  final List<MCPAnalyticsGroup> groups;

  factory MCPAnalyticsResponse.fromJson(Map<String, dynamic> json) {
    final rawCounts = json['counts'];
    return MCPAnalyticsResponse(
      from: _parseTime(json['from_ms'] ?? json['from']),
      to: _parseTime(json['to_ms'] ?? json['to']),
      groupBy: _str(json['group_by'], 'tool'),
      counts: rawCounts is Map
          ? MCPCallStatusCounts.fromJson(rawCounts.cast<String, dynamic>())
          : const MCPCallStatusCounts(),
      avgDurationMs: _int(json['avg_duration_ms']),
      groups: _listMap(json['groups'], MCPAnalyticsGroup.fromJson),
    );
  }
}

class MCPToolContentBlock {
  const MCPToolContentBlock({
    required this.type,
    this.text = '',
    this.data = '',
    this.mimeType = '',
    this.uri = '',
    this.name = '',
    this.description = '',
  });

  final String type;
  final String text;
  final String data;
  final String mimeType;
  final String uri;
  final String name;
  final String description;

  factory MCPToolContentBlock.fromJson(Map<String, dynamic> json) {
    return MCPToolContentBlock(
      type: _str(json['type'], 'text'),
      text: _str(json['text']),
      data: _str(json['data']),
      mimeType: _str(json['mime_type']),
      uri: _str(json['uri']),
      name: _str(json['name']),
      description: _str(json['description']),
    );
  }
}

class MCPToolTestResult {
  const MCPToolTestResult({
    this.ok = false,
    this.dryRun = false,
    this.isError = false,
    this.durationMs = 0,
    this.serviceId = '',
    this.resolvedUpstream = '',
    this.resolvedTool = '',
    this.effectiveName = '',
    this.content = const [],
    this.structuredContent,
    this.redactedRequest = '',
    this.redactedResponse = '',
    this.truncated = false,
    this.error = '',
  });

  final bool ok;
  final bool dryRun;
  final bool isError;
  final int durationMs;
  final String serviceId;
  final String resolvedUpstream;
  final String resolvedTool;
  final String effectiveName;
  final List<MCPToolContentBlock> content;
  final dynamic structuredContent;
  final String redactedRequest;
  final String redactedResponse;
  final bool truncated;
  final String error;

  factory MCPToolTestResult.fromJson(Map<String, dynamic> json) {
    return MCPToolTestResult(
      ok: json['ok'] == true,
      dryRun: json['dry_run'] == true,
      isError: json['is_error'] == true,
      durationMs: _int(json['duration_ms']),
      serviceId: _str(json['service_id']),
      resolvedUpstream: _str(json['resolved_upstream']),
      resolvedTool: _str(json['resolved_tool']),
      effectiveName: _str(json['effective_name']),
      content: _listMap(json['content'], MCPToolContentBlock.fromJson),
      structuredContent: json['structured_content'],
      redactedRequest: _str(json['redacted_request']),
      redactedResponse: _str(json['redacted_response']),
      truncated: json['truncated'] == true,
      error: _err(json['error']),
    );
  }
}

class MCPUpstreamTestResult {
  const MCPUpstreamTestResult({
    this.ok = false,
    this.serviceId = '',
    this.transport = '',
    this.durationMs = 0,
    this.serverName = '',
    this.serverVersion = '',
    this.instructions = '',
    this.toolCount = 0,
    this.estimatedTokens = 0,
    this.tools = const [],
    this.error = '',
  });

  final bool ok;
  final String serviceId;
  final String transport;
  final int durationMs;
  final String serverName;
  final String serverVersion;
  final String instructions;
  final int toolCount;
  final int estimatedTokens;
  final List<MCPCatalogToolItem> tools;
  final String error;

  factory MCPUpstreamTestResult.fromJson(Map<String, dynamic> json) {
    return MCPUpstreamTestResult(
      ok: json['ok'] == true,
      serviceId: _str(json['service_id']),
      transport: _str(json['transport']),
      durationMs: _int(json['duration_ms']),
      serverName: _str(json['server_name']),
      serverVersion: _str(json['server_version']),
      instructions: _str(json['instructions']),
      toolCount: _int(json['tool_count']),
      estimatedTokens: _int(json['estimated_tokens']),
      tools: _listMap(json['tools'], MCPCatalogToolItem.fromJson),
      error: _err(json['error']),
    );
  }
}

class MCPServiceLogEntry {
  const MCPServiceLogEntry({
    this.timestamp,
    required this.stream,
    required this.line,
  });

  final DateTime? timestamp;
  final String stream;
  final String line;

  factory MCPServiceLogEntry.fromJson(Map<String, dynamic> json) {
    return MCPServiceLogEntry(
      timestamp: _parseTime(json['timestamp_ms'] ?? json['timestamp']),
      stream: _str(json['stream'], 'stdout'),
      line: _str(json['line']),
    );
  }
}

class MCPServiceLogsResult {
  const MCPServiceLogsResult({
    required this.serviceId,
    this.entries = const [],
    this.total = 0,
    this.capacity = 0,
    this.truncated = false,
  });

  final String serviceId;
  final List<MCPServiceLogEntry> entries;
  final int total;
  final int capacity;
  final bool truncated;

  factory MCPServiceLogsResult.fromJson(Map<String, dynamic> json) {
    return MCPServiceLogsResult(
      serviceId: _str(json['service_id']),
      entries: _listMap(json['entries'], MCPServiceLogEntry.fromJson),
      total: _int(json['total']),
      capacity: _int(json['capacity']),
      truncated: json['truncated'] == true,
    );
  }
}

class MCPLifecycleActionResult {
  const MCPLifecycleActionResult({
    this.ok = false,
    this.action = '',
    this.serviceId = '',
    this.status = '',
    this.health = '',
    this.lifecycle,
    this.sleptCount = 0,
    this.error = '',
  });

  final bool ok;
  final String action;
  final String serviceId;
  final String status;
  final String health;
  final MCPManagedServiceStatus? lifecycle;
  final int sleptCount;
  final String error;

  factory MCPLifecycleActionResult.fromJson(Map<String, dynamic> json) {
    final rawLc = json['lifecycle'];
    return MCPLifecycleActionResult(
      ok: json['ok'] == true,
      action: _str(json['action']),
      serviceId: _str(json['service_id']),
      status: _str(json['status']),
      health: _str(json['health']),
      lifecycle: rawLc is Map
          ? MCPManagedServiceStatus.fromJson(rawLc.cast<String, dynamic>())
          : null,
      sleptCount: _int(json['slept_count']),
      error: _err(json['error']),
    );
  }
}

class MCPFlushPrefixCacheResult {
  const MCPFlushPrefixCacheResult({
    this.ok = false,
    this.syncedSessions = 0,
    this.activeSessions = 0,
    this.configVersion = 0,
  });

  final bool ok;
  final int syncedSessions;
  final int activeSessions;
  final int configVersion;

  factory MCPFlushPrefixCacheResult.fromJson(Map<String, dynamic> json) {
    return MCPFlushPrefixCacheResult(
      ok: json['ok'] == true,
      syncedSessions: _int(json['synced_sessions']),
      activeSessions: _int(json['active_sessions']),
      configVersion: _int(json['config_version']),
    );
  }
}

// ---- 客户端一键接入、扫描导入、差异预览与快照回滚 ----

class MCPClientPathState {
  const MCPClientPathState({
    required this.path,
    this.fileExists = false,
    this.configured = false,
    this.reusableOldMcps = const [],
  });

  final String path;
  final bool fileExists;
  final bool configured;
  final List<String> reusableOldMcps;

  factory MCPClientPathState.fromJson(Map<String, dynamic> json) {
    return MCPClientPathState(
      path: _str(json['path']),
      fileExists: json['file_exists'] == true,
      configured: json['configured'] == true,
      reusableOldMcps: _strList(json['reusable_old_mcps']),
    );
  }
}

class MCPClientSetupStatus {
  const MCPClientSetupStatus({
    required this.client,
    this.displayName = '',
    this.format = kMCPClientFormatJSON,
    this.supported = true,
    this.installed = false,
    this.defaultPath = '',
    this.candidatePaths = const [],
    this.fileExists = false,
    this.configured = false,
    this.serverKey = '',
    this.reusableOldMcps = const [],
    this.pathStates = const [],
  });

  final String client;
  final String displayName;
  final String format;
  final bool supported;
  final bool installed;
  final String defaultPath;
  final List<String> candidatePaths;
  final bool fileExists;
  final bool configured;
  final String serverKey;
  final List<String> reusableOldMcps;
  final List<MCPClientPathState> pathStates;

  String get title =>
      displayName.trim().isNotEmpty ? displayName.trim() : mcpClientDisplayName(client);

  factory MCPClientSetupStatus.fromJson(Map<String, dynamic> json) {
    return MCPClientSetupStatus(
      client: _str(json['client']),
      displayName: _str(json['display_name']),
      format: _str(json['format'], kMCPClientFormatJSON),
      supported: json['supported'] is bool ? json['supported'] as bool : true,
      installed: json['installed'] == true,
      defaultPath: _str(json['default_path']),
      candidatePaths: _strList(json['candidate_paths']),
      fileExists: json['file_exists'] == true,
      configured: json['configured'] == true,
      serverKey: _str(json['server_key']),
      reusableOldMcps: _strList(json['reusable_old_mcps']),
      pathStates: _listMap(json['path_states'], MCPClientPathState.fromJson),
    );
  }

  MCPClientSetupStatus copyWith({
    bool? installed,
    bool? fileExists,
    bool? configured,
    String? serverKey,
  }) {
    return MCPClientSetupStatus(
      client: client,
      displayName: displayName,
      format: format,
      supported: supported,
      installed: installed ?? this.installed,
      defaultPath: defaultPath,
      candidatePaths: candidatePaths,
      fileExists: fileExists ?? this.fileExists,
      configured: configured ?? this.configured,
      serverKey: serverKey ?? this.serverKey,
      reusableOldMcps: reusableOldMcps,
      pathStates: pathStates,
    );
  }
}

class MCPClientSnapshot {
  const MCPClientSnapshot({
    required this.id,
    required this.client,
    required this.targetPath,
    this.backupFile = '',
    this.existedBefore = false,
    this.sha256Before = '',
    this.createdAt,
    this.archivedUpstreams = const [],
    this.serverKey = '',
    this.kind = kMCPSnapshotKindApply,
    this.matchesCurrent = false,
  });

  final String id;
  final String client;
  final String targetPath;
  final String backupFile;
  final bool existedBefore;
  final String sha256Before;
  final DateTime? createdAt;
  final List<String> archivedUpstreams;
  final String serverKey;
  final String kind;
  final bool matchesCurrent;

  factory MCPClientSnapshot.fromJson(Map<String, dynamic> json) {
    return MCPClientSnapshot(
      id: _str(json['id']),
      client: _str(json['client']),
      targetPath: _str(json['target_path']),
      backupFile: _str(json['backup_file']),
      existedBefore: json['existed_before'] == true,
      sha256Before: _str(json['sha256_before']),
      createdAt: _parseTime(json['created_at_ms'] ?? json['created_at']),
      archivedUpstreams: _strList(json['archived_upstreams']),
      serverKey: _str(json['server_key']),
      kind: _str(json['kind'], kMCPSnapshotKindApply),
      matchesCurrent: json['matches_current'] == true,
    );
  }
}

class MCPClientPreviewResult {
  const MCPClientPreviewResult({
    this.ok = false,
    required this.client,
    this.targetPath = '',
    this.serverKey = kMCPDefaultServerKey,
    this.fileExists = false,
    this.configured = false,
    this.upToDate = false,
    this.reusableOldMcps = const [],
    this.currentContent = '',
    this.proposedContent = '',
    this.diffText = '',
    this.truncated = false,
  });

  final bool ok;
  final String client;
  final String targetPath;
  final String serverKey;
  final bool fileExists;
  final bool configured;
  final bool upToDate;
  final List<String> reusableOldMcps;
  final String currentContent;
  final String proposedContent;
  final String diffText;
  final bool truncated;

  factory MCPClientPreviewResult.fromJson(Map<String, dynamic> json) {
    return MCPClientPreviewResult(
      ok: json['ok'] == true,
      client: _str(json['client']),
      targetPath: _str(json['target_path']),
      serverKey: _str(json['server_key'], kMCPDefaultServerKey),
      fileExists: json['file_exists'] == true,
      configured: json['configured'] == true,
      upToDate: json['up_to_date'] == true,
      reusableOldMcps: _strList(json['reusable_old_mcps']),
      currentContent: _str(json['current_content']),
      proposedContent: _str(json['proposed_content']),
      diffText: _str(json['diff_text']),
      truncated: json['truncated'] == true,
    );
  }
}

class MCPClientApplyResult {
  const MCPClientApplyResult({
    this.ok = false,
    this.client = '',
    this.targetPath = '',
    this.serverKey = '',
    this.configured = false,
    this.unchanged = false,
    this.archivedUpstreams = const [],
    this.snapshot,
  });

  final bool ok;
  final String client;
  final String targetPath;
  final String serverKey;
  final bool configured;
  final bool unchanged;
  final List<String> archivedUpstreams;
  final MCPClientSnapshot? snapshot;

  factory MCPClientApplyResult.fromJson(Map<String, dynamic> json) {
    final rawSnap = json['snapshot'];
    return MCPClientApplyResult(
      ok: json['ok'] == true,
      client: _str(json['client']),
      targetPath: _str(json['target_path']),
      serverKey: _str(json['server_key']),
      configured: json['configured'] == true,
      unchanged: json['unchanged'] == true,
      archivedUpstreams: _strList(json['archived_upstreams']),
      snapshot: rawSnap is Map
          ? MCPClientSnapshot.fromJson(rawSnap.cast<String, dynamic>())
          : null,
    );
  }
}

class MCPClientSnapshotsResult {
  const MCPClientSnapshotsResult({this.items = const []});

  final List<MCPClientSnapshot> items;

  factory MCPClientSnapshotsResult.fromJson(Map<String, dynamic> json) {
    return MCPClientSnapshotsResult(
      items: _listMap(json['items'], MCPClientSnapshot.fromJson),
    );
  }
}

class MCPClientSnapshotContent {
  const MCPClientSnapshotContent({
    required this.snapshot,
    this.snapshotContent = '',
    this.currentContent = '',
    this.restoredPreviewContent = '',
    this.snapshotBytes = 0,
    this.currentBytes = 0,
    this.truncated = false,
    this.binary = false,
  });

  final MCPClientSnapshot snapshot;
  final String snapshotContent;
  final String currentContent;
  final String restoredPreviewContent;
  final int snapshotBytes;
  final int currentBytes;
  final bool truncated;
  final bool binary;

  factory MCPClientSnapshotContent.fromJson(Map<String, dynamic> json) {
    final rawSnap = json['snapshot'];
    return MCPClientSnapshotContent(
      snapshot: rawSnap is Map
          ? MCPClientSnapshot.fromJson(rawSnap.cast<String, dynamic>())
          : const MCPClientSnapshot(id: '', client: '', targetPath: ''),
      snapshotContent: _str(json['snapshot_content']),
      currentContent: _str(json['current_content']),
      restoredPreviewContent: _str(json['restored_preview_content']),
      snapshotBytes: _int(json['snapshot_bytes']),
      currentBytes: _int(json['current_bytes']),
      truncated: json['truncated'] == true,
      binary: json['binary'] == true,
    );
  }
}

class MCPClientRestoreResult {
  const MCPClientRestoreResult({
    this.ok = false,
    this.restoredId = '',
    this.client = '',
    this.targetPath = '',
    this.removedFile = false,
    this.preRestoreSnapshotId = '',
    this.alreadyMatched = false,
    this.reusedExistingBackup = false,
    this.backupCreated = false,
  });

  final bool ok;
  final String restoredId;
  final String client;
  final String targetPath;
  final bool removedFile;
  final String preRestoreSnapshotId;
  final bool alreadyMatched;
  final bool reusedExistingBackup;
  final bool backupCreated;

  factory MCPClientRestoreResult.fromJson(Map<String, dynamic> json) {
    return MCPClientRestoreResult(
      ok: json['ok'] == true,
      restoredId: _str(json['restored_id']),
      client: _str(json['client']),
      targetPath: _str(json['target_path']),
      removedFile: json['removed_file'] == true,
      preRestoreSnapshotId: _str(json['pre_restore_snapshot_id']),
      alreadyMatched: json['already_matched'] == true,
      reusedExistingBackup: json['reused_existing_backup'] == true,
      backupCreated: json['backup_created'] == true,
    );
  }
}

class MCPClientDeleteSnapshotsResult {
  const MCPClientDeleteSnapshotsResult({
    this.ok = false,
    this.deletedCount = 0,
    this.id = '',
  });

  final bool ok;
  final int deletedCount;
  final String id;

  factory MCPClientDeleteSnapshotsResult.fromJson(Map<String, dynamic> json) {
    return MCPClientDeleteSnapshotsResult(
      ok: json['ok'] == true,
      deletedCount: _int(json['deleted_count']),
      id: _str(json['id']),
    );
  }
}

class MCPImportCandidate {
  const MCPImportCandidate({
    required this.id,
    required this.sourceClient,
    required this.sourcePath,
    required this.rawName,
    required this.suggestedId,
    required this.transport,
    this.isRemote = false,
    this.defaultTarget = kMCPImportTargetDeviceOverride,
    required this.redactedDefinition,
    this.detectedSecrets = const [],
    this.conflict = kMCPImportConflictNone,
    this.skippedReason = '',
  });

  final String id;
  final String sourceClient;
  final String sourcePath;
  final String rawName;
  final String suggestedId;
  final String transport;
  final bool isRemote;
  final String defaultTarget;
  final MCPUpstreamTemplate redactedDefinition;
  final List<String> detectedSecrets;
  final String conflict;
  final String skippedReason;

  factory MCPImportCandidate.fromJson(Map<String, dynamic> json) {
    final rawDef = json['redacted_definition'];
    final remote = json['is_remote'] == true;
    return MCPImportCandidate(
      id: _str(json['id']),
      sourceClient: _str(json['source_client']),
      sourcePath: _str(json['source_path']),
      rawName: _str(json['raw_name']),
      suggestedId: _str(json['suggested_id']),
      transport: _str(json['transport'], kMCPTransportStdio),
      isRemote: remote,
      defaultTarget: _str(
        json['default_target'],
        remote ? kMCPImportTargetGlobal : kMCPImportTargetDeviceOverride,
      ),
      redactedDefinition: rawDef is Map
          ? MCPUpstreamTemplate.fromJson(rawDef.cast<String, dynamic>())
          : MCPUpstreamTemplate(
              id: _str(json['suggested_id']),
              transport: _str(json['transport'], kMCPTransportStdio),
            ),
      detectedSecrets: _strList(json['detected_secrets']),
      conflict: _str(json['conflict'], kMCPImportConflictNone),
      skippedReason: _str(json['skipped_reason']),
    );
  }
}

class MCPClientScanResult {
  const MCPClientScanResult({
    required this.machineId,
    this.mcpBaseUrl = '',
    this.clients = const [],
    this.candidates = const [],
    this.scannedAt,
  });

  final String machineId;
  final String mcpBaseUrl;
  final List<MCPClientSetupStatus> clients;
  final List<MCPImportCandidate> candidates;
  final DateTime? scannedAt;

  factory MCPClientScanResult.fromJson(Map<String, dynamic> json) {
    return MCPClientScanResult(
      machineId: _str(json['machine_id']),
      mcpBaseUrl: _str(json['mcp_base_url']),
      clients: _listMap(json['clients'], MCPClientSetupStatus.fromJson),
      candidates: _listMap(json['candidates'], MCPImportCandidate.fromJson),
      scannedAt: _parseTime(json['scanned_at_ms'] ?? json['scanned_at']),
    );
  }

  MCPClientScanResult copyWith({
    List<MCPClientSetupStatus>? clients,
    List<MCPImportCandidate>? candidates,
    DateTime? scannedAt,
  }) {
    return MCPClientScanResult(
      machineId: machineId,
      mcpBaseUrl: mcpBaseUrl,
      clients: clients ?? this.clients,
      candidates: candidates ?? this.candidates,
      scannedAt: scannedAt ?? this.scannedAt,
    );
  }
}

class MCPImportSelection {
  const MCPImportSelection({
    required this.candidateId,
    this.sourceClient = '',
    this.sourcePath = '',
    this.rawName = '',
    required this.target,
    this.projectId = '',
    this.upstreamId = '',
    this.overwrite = false,
    this.extractSecrets = true,
  });

  final String candidateId;
  final String sourceClient;
  final String sourcePath;
  final String rawName;
  final String target;
  final String projectId;
  final String upstreamId;
  final bool overwrite;
  final bool extractSecrets;

  Map<String, dynamic> toJson() => {
        'candidate_id': candidateId,
        if (sourceClient.isNotEmpty) 'source_client': sourceClient,
        if (sourcePath.isNotEmpty) 'source_path': sourcePath,
        if (rawName.isNotEmpty) 'raw_name': rawName,
        'target': target,
        if (projectId.isNotEmpty) 'project_id': projectId,
        if (upstreamId.isNotEmpty) 'upstream_id': upstreamId,
        if (overwrite) 'overwrite': overwrite,
        if (extractSecrets) 'extract_secrets': extractSecrets,
      };
}

class MCPClientImportResult {
  const MCPClientImportResult({
    this.ok = false,
    this.imported = 0,
    this.created = 0,
    this.updated = 0,
    this.skipped = 0,
    this.secretsCreated = 0,
    this.configVersion = 0,
    this.importedIds = const [],
    this.warnings = const [],
  });

  final bool ok;
  final int imported;
  final int created;
  final int updated;
  final int skipped;
  final int secretsCreated;
  final int configVersion;
  final List<String> importedIds;
  final List<String> warnings;

  factory MCPClientImportResult.fromJson(Map<String, dynamic> json) {
    return MCPClientImportResult(
      ok: json['ok'] == true,
      imported: _int(json['imported']),
      created: _int(json['created']),
      updated: _int(json['updated']),
      skipped: _int(json['skipped']),
      secretsCreated: _int(json['secrets_created']),
      configVersion: _int(json['config_version']),
      importedIds: _strList(json['imported_ids']),
      warnings: _strList(json['warnings']),
    );
  }
}

class MCPMutationResponse {
  const MCPMutationResponse({
    this.ok = false,
    this.version = 0,
    this.settings,
    this.upstream,
    this.project,
    this.override,
    this.secret,
    this.token,
    this.toolOverride,
  });

  final bool ok;
  final int version;
  final MCPGatewaySettings? settings;
  final MCPUpstreamTemplate? upstream;
  final MCPProject? project;
  final MCPDeviceOverride? override;
  final MCPSecretMeta? secret;
  final MCPEntryToken? token;
  final MCPToolOverride? toolOverride;

  factory MCPMutationResponse.fromJson(Map<String, dynamic> json) {
    return MCPMutationResponse(
      ok: json['ok'] == true,
      version: _int(json['version']),
      settings: json['settings'] is Map
          ? MCPGatewaySettings.fromJson(
              (json['settings'] as Map).cast<String, dynamic>(),
            )
          : null,
      upstream: json['upstream'] is Map
          ? MCPUpstreamTemplate.fromJson(
              (json['upstream'] as Map).cast<String, dynamic>(),
            )
          : null,
      project: json['project'] is Map
          ? MCPProject.fromJson(
              (json['project'] as Map).cast<String, dynamic>(),
            )
          : null,
      override: (json['device_override'] ?? json['override']) is Map
          ? MCPDeviceOverride.fromJson(
              ((json['device_override'] ?? json['override']) as Map)
                  .cast<String, dynamic>(),
            )
          : null,
      secret: json['secret'] is Map
          ? MCPSecretMeta.fromJson(
              (json['secret'] as Map).cast<String, dynamic>(),
            )
          : null,
      token: json['token'] is Map
          ? MCPEntryToken.fromJson(
              (json['token'] as Map).cast<String, dynamic>(),
            )
          : null,
      toolOverride: json['tool_override'] is Map
          ? MCPToolOverride.fromJson(
              (json['tool_override'] as Map).cast<String, dynamic>(),
            )
          : null,
    );
  }
}

class MCPCommandPayload {
  const MCPCommandPayload({
    this.serviceId = '',
    this.scope = '',
    this.upstreamId = '',
    this.projectId = '',
    this.client = '',
    this.targetPath = '',
    this.serverKey = '',
    this.tokenId = '',
    this.archiveOldMcps = false,
    this.archiveKeys = const [],
    this.snapshotId = '',
    this.expectedSha256 = '',
    this.keepLatest = 0,
    this.includeCandidates = false,
    this.force = false,
    this.imports = const [],
    this.toolName = '',
    this.clientKind = '',
    this.arguments,
    this.dryRun = false,
    this.timeoutSec = 0,
    this.callId = '',
    this.logLines = 0,
    this.includeAlwaysOn = false,
    this.sessionIds = const [],
    this.targetVersion = 0,
    this.proxy,
    this.testUrl = '',
  });

  final String serviceId;
  final String scope;
  final String upstreamId;
  final String projectId;
  final String client;
  final String targetPath;
  final String serverKey;
  final String tokenId;
  final bool archiveOldMcps;
  final List<String> archiveKeys;
  final String snapshotId;
  final String expectedSha256;
  final int keepLatest;
  final bool includeCandidates;
  final bool force;
  final List<MCPImportSelection> imports;
  final String toolName;
  final String clientKind;
  final dynamic arguments;
  final bool dryRun;
  final int timeoutSec;
  final String callId;
  final int logLines;
  final bool includeAlwaysOn;
  final List<String> sessionIds;
  final int targetVersion;
  final MCPProxyConfig? proxy;
  final String testUrl;

  Map<String, dynamic> toJson() => {
        if (serviceId.isNotEmpty) 'service_id': serviceId,
        if (scope.isNotEmpty) 'scope': scope,
        if (upstreamId.isNotEmpty) 'upstream_id': upstreamId,
        if (projectId.isNotEmpty) 'project_id': projectId,
        if (client.isNotEmpty) 'client': client,
        if (targetPath.isNotEmpty) 'target_path': targetPath,
        if (serverKey.isNotEmpty) 'server_key': serverKey,
        if (tokenId.isNotEmpty) 'token_id': tokenId,
        if (archiveOldMcps) 'archive_old_mcps': archiveOldMcps,
        if (archiveKeys.isNotEmpty) 'archive_keys': archiveKeys,
        if (snapshotId.isNotEmpty) 'snapshot_id': snapshotId,
        if (expectedSha256.isNotEmpty) 'expected_sha256': expectedSha256,
        if (keepLatest > 0) 'keep_latest': keepLatest,
        if (includeCandidates) 'include_candidates': includeCandidates,
        if (force) 'force': force,
        if (imports.isNotEmpty)
          'imports': [for (final item in imports) item.toJson()],
        if (toolName.isNotEmpty) 'tool_name': toolName,
        if (clientKind.isNotEmpty) 'client_kind': clientKind,
        if (arguments != null) 'arguments': arguments,
        if (dryRun) 'dry_run': dryRun,
        if (timeoutSec > 0) 'timeout_sec': timeoutSec,
        if (callId.isNotEmpty) 'call_id': callId,
        if (logLines > 0) 'log_lines': logLines,
        if (includeAlwaysOn) 'include_always_on': includeAlwaysOn,
        if (sessionIds.isNotEmpty) 'session_ids': sessionIds,
        if (targetVersion > 0) 'target_version': targetVersion,
        if (proxy != null) 'proxy': proxy!.toJson(),
        if (testUrl.trim().isNotEmpty) 'test_url': testUrl.trim(),
      };

  /// 包装成 `CommandPayload` 外层 `{mcp: ...}` 结构。
  Map<String, dynamic> toCommandPayload() => {'mcp': toJson()};
}

/// 辅助格式化 JSON 字符串用于调用详情/试跑结果阅读。
String prettyFormatMcpJson(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  try {
    final decoded = jsonDecode(trimmed);
    return const JsonEncoder.withIndent('  ').convert(decoded);
  } catch (_) {
    return trimmed;
  }
}

/// 实时路由页按需 WebSocket 推送的单次工具调用生命周期事件（开始执行 / 执行完成）。
class MCPLiveCallEvent {
  const MCPLiveCallEvent({
    required this.callId,
    required this.machineId,
    this.machineName = '',
    this.sessionId = '',
    this.agentSessionId = '',
    this.clientName = '',
    this.clientKind = '',
    this.tokenName = '',
    this.projectId = '',
    required this.upstreamId,
    required this.serviceId,
    required this.toolName,
    this.originalToolName = '',
    required this.phase,
    this.status = '',
    this.durationMs = 0,
    this.errorSummary = '',
    this.startedAt,
    this.at,
  });

  final String callId;
  final String machineId;
  final String machineName;
  final String sessionId;
  final String agentSessionId;
  final String clientName;
  final String clientKind;
  final String tokenName;
  final String projectId;
  final String upstreamId;
  final String serviceId;
  final String toolName;
  final String originalToolName;
  final String phase;
  final String status;
  final int durationMs;
  final String errorSummary;
  final DateTime? startedAt;
  final DateTime? at;

  bool get isStarted => phase == kMCPLiveCallPhaseStarted;
  bool get isFinished => phase == kMCPLiveCallPhaseFinished;

  factory MCPLiveCallEvent.fromJson(Map<String, dynamic> json) {
    return MCPLiveCallEvent(
      callId: _str(json['call_id']),
      machineId: _str(json['machine_id']),
      machineName: _str(json['machine_name']),
      sessionId: _str(json['session_id']),
      agentSessionId: _str(json['agent_session_id']),
      clientName: _str(json['client_name']),
      clientKind: _str(json['client_kind']),
      tokenName: _str(json['token_name']),
      projectId: _str(json['project_id']),
      upstreamId: _str(json['upstream_id']),
      serviceId: _str(json['service_id']),
      toolName: _str(json['tool_name']),
      originalToolName: _str(json['original_tool_name']),
      phase: _str(json['phase'], kMCPLiveCallPhaseStarted),
      status: _str(json['status']),
      durationMs: _int(json['duration_ms']),
      errorSummary: _str(json['error_summary']),
      startedAt: _parseTime(json['started_at_ms'] ?? json['started_at']),
      at: _parseTime(json['at_ms'] ?? json['at']),
    );
  }

  /// 将完成态实时事件转为调用摘要，便于即时更新底部轨迹条与脉冲动效。
  MCPCallSummary toCallSummary() {
    return MCPCallSummary(
      callId: callId,
      machineId: machineId,
      machineName: machineName,
      sessionId: sessionId,
      agentSessionId: agentSessionId,
      clientName: clientName,
      clientKind: clientKind,
      tokenName: tokenName,
      projectId: projectId,
      upstreamId: upstreamId,
      serviceId: serviceId,
      toolName: toolName,
      originalToolName: originalToolName,
      status: status.isEmpty ? kMCPCallStatusOK : status,
      durationMs: durationMs,
      errorSummary: errorSummary,
      hasDetail: true,
      occurredAt: startedAt ?? at ?? DateTime.now(),
    );
  }
}

// ---- 私有安全解析辅助 ----

String _str(dynamic v, [String fallback = '']) {
  if (v == null) return fallback;
  final s = '$v';
  return s.isEmpty ? fallback : s;
}

int _int(dynamic v, [int fallback = 0]) {
  if (v == null) return fallback;
  if (v is int) return v;
  if (v is num) return v.toInt();
  return int.tryParse('$v') ?? fallback;
}

int? _nullableInt(dynamic v) {
  if (v == null) return null;
  if (v is int) return v;
  if (v is num) return v.toInt();
  return int.tryParse('$v');
}

double _double(dynamic v, [double fallback = 0.0]) {
  if (v == null) return fallback;
  if (v is double) return v;
  if (v is num) return v.toDouble();
  return double.tryParse('$v') ?? fallback;
}

String _err(dynamic v) {
  if (v == null) return '';
  if (v is Map) {
    final msg = '${v['message'] ?? ''}'.trim();
    if (msg.isNotEmpty) return msg;
    final code = '${v['code'] ?? ''}'.trim();
    if (code.isNotEmpty) return code;
  }
  return _str(v);
}

DateTime? _parseTime(dynamic v) {
  if (v == null) return null;
  if (v is DateTime) return v;
  if (v is num) {
    final n = v.toInt();
    if (n <= 0) return null;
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

List<String> _strList(dynamic v) {
  if (v is! List) return const [];
  return [for (final item in v) if (item != null) '$item'];
}

Map<String, String> _strMap(dynamic v) {
  if (v is! Map) return const {};
  final out = <String, String>{};
  v.forEach((k, val) {
    if (k != null && val != null) {
      out['$k'] = '$val';
    }
  });
  return out;
}

List<T> _listMap<T>(dynamic v, T Function(Map<String, dynamic>) parser) {
  if (v is! List) return const [];
  return [
    for (final item in v)
      if (item is Map) parser(item.cast<String, dynamic>()),
  ];
}

/// 单条 MCP 上游服务的代理可见性批量更新项。
class MCPAgentVisibilityBatchItem {
  const MCPAgentVisibilityBatchItem({
    this.scope = kMCPScopeGlobal,
    this.machineId = '',
    required this.upstreamId,
    required this.enabled,
    this.clearDeviceOverride = false,
  });

  final String scope; // global | device_local
  final String machineId;
  final String upstreamId;
  final bool enabled;
  final bool clearDeviceOverride;

  bool get isDeviceScopedOverride =>
      scope != 'device_local' &&
      machineId.trim().isNotEmpty &&
      machineId.trim() != '*';

  String get serviceId {
    final sc = scope.trim().isEmpty ? kMCPScopeGlobal : scope.trim();
    return '$sc/${upstreamId.trim().toLowerCase()}';
  }

  String get targetKey {
    final uid = upstreamId.trim().toLowerCase();
    final mid = machineId.trim();
    if (scope == 'device_local') return 'device_local:$mid:$uid';
    if (isDeviceScopedOverride) return 'device_override:$mid:$scope:$uid';
    return 'global:$uid';
  }

  Map<String, dynamic> toJson() => {
        'scope': scope,
        if (machineId.trim().isNotEmpty) 'machine_id': machineId.trim(),
        'upstream_id': upstreamId,
        'enabled': enabled,
        if (clearDeviceOverride) 'clear_device_override': true,
      };
}

/// 批量更新 MCP 代理可见性的响应体。
class MCPAgentVisibilityBatchResponse {
  const MCPAgentVisibilityBatchResponse({
    this.ok = false,
    this.version = 0,
    this.updatedUpstreams = const [],
    this.updatedOverrides = const [],
  });

  final bool ok;
  final int version;
  final List<MCPUpstreamTemplate> updatedUpstreams;
  final List<MCPDeviceOverride> updatedOverrides;

  factory MCPAgentVisibilityBatchResponse.fromJson(Map<String, dynamic> json) {
    return MCPAgentVisibilityBatchResponse(
      ok: json['ok'] == true,
      version: _int(json['version']),
      updatedUpstreams:
          _listMap(json['updated_upstreams'], MCPUpstreamTemplate.fromJson),
      updatedOverrides:
          _listMap(json['updated_overrides'], MCPDeviceOverride.fromJson),
    );
  }
}
