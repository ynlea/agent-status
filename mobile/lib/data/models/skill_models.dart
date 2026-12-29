// 技能管理协议常量与领域模型（与 pkg/apitypes/skills.go 1:1 对齐）。

const int kSkillDefaultMaxCompressedBytes = 20 << 20; // 20 MiB
const int kSkillDefaultMaxUncompressedBytes = 64 << 20; // 64 MiB
const int kSkillDefaultMaxFileCount = 500;
const int kSkillReadFileMaxBytes = 48 * 1024; // 48 KiB
const int kSkillMaxSnapshotsPerMachine = 10;
const int kSkillDefaultUpdateIntervalHours = 24;

// 技能作用域枚举。
const String kSkillScopeGlobal = 'global';
const String kSkillScopeDeviceLocal = 'device_local';
const String kSkillScopeProject = 'project';

// 分发落盘策略枚举。
const String kSkillDeployModeAuto = 'auto';
const String kSkillDeployModeSymlink = 'symlink';
const String kSkillDeployModeJunction = 'junction';
const String kSkillDeployModeCopy = 'copy';

// 目标磁盘路径五态分类枚举（Fail-Closed 保护核心）。
const String kSkillTargetStateAbsent = 'absent';
const String kSkillTargetStateManagedClean = 'managed_clean';
const String kSkillTargetStateManagedDirty = 'managed_dirty';
const String kSkillTargetStateSharedByOtherAgent = 'shared_by_other_agent';
const String kSkillTargetStateUnmanagedExternal = 'unmanaged_external';

// 技能来源类型枚举。
const String kSkillSourceKindGitHub = 'github';
const String kSkillSourceKindGit = 'git';
const String kSkillSourceKindPrivateGit = 'private_git';
const String kSkillSourceKindLocal = 'local';
const String kSkillSourceKindArchive = 'archive';
const String kSkillSourceKindMarket = 'market';
const String kSkillSourceKindScanImport = 'scan_import';

// 在线公开技能市场标识。
const String kSkillMarketSkillsSh = 'skills.sh';
const String kSkillMarketClawHub = 'clawhub';

// 私有源认证方式枚举。
const String kSkillSourceAuthNone = 'none';
const String kSkillSourceAuthToken = 'token';
const String kSkillSourceAuthBasic = 'basic';
const String kSkillSourceAuthSSH = 'ssh';

// 静态安全审计风险等级枚举。
const String kSkillAuditSeverityNone = 'none';
const String kSkillAuditSeverityLow = 'low';
const String kSkillAuditSeverityMedium = 'medium';
const String kSkillAuditSeverityHigh = 'high';

// 冲突类型与三选一处置动作枚举。
const String kSkillConflictKindManagedDirty = 'managed_dirty';
const String kSkillConflictKindUnmanagedExternal = 'unmanaged_external';
const String kSkillConflictKindBrokenTarget = 'broken_target';
const String kSkillConflictKindHashMismatch = 'hash_mismatch';

const String kSkillConflictActionKeepLocal = 'keep_local';
const String kSkillConflictActionAdoptToHub = 'adopt_to_hub';
const String kSkillConflictActionSnapshotAndOverwrite =
    'snapshot_and_overwrite';

// 单机同步汇总状态枚举。
const String kSkillSyncStateSynced = 'synced';
const String kSkillSyncStatePending = 'pending';
const String kSkillSyncStateConflict = 'conflict';
const String kSkillSyncStateError = 'error';
const String kSkillSyncStateDisabled = 'disabled';

// 快照来源类型枚举。
const String kSkillSnapshotKindApply = 'apply';
const String kSkillSnapshotKindOverwrite = 'overwrite';
const String kSkillSnapshotKindRemove = 'remove';
const String kSkillSnapshotKindPreRestore = 'pre_restore';

// 代理运行环境分类枚举。
const String kSkillClientEnvNative = 'native';
const String kSkillClientEnvOrca = 'orca';
const String kSkillClientEnvWSL = 'wsl';
const String kSkillClientEnvProject = 'project';
const String kSkillClientEnvCustom = 'custom';

// 分发动作类型枚举。
const String kSkillApplyActionCreate = 'create';
const String kSkillApplyActionUpdate = 'update';
const String kSkillApplyActionRemove = 'remove';
const String kSkillApplyActionDecrementRef = 'decrement_ref';
const String kSkillApplyActionConflict = 'conflict';
const String kSkillApplyActionNoop = 'noop';

// 批量导入单条技能处理结果枚举。
const String kSkillImportItemStatusCreated = 'created';
const String kSkillImportItemStatusUpdated = 'updated';
const String kSkillImportItemStatusSkipped = 'skipped';
const String kSkillImportItemStatusConflict = 'conflict';
const String kSkillImportItemStatusBlockedHighRisk = 'blocked_high_risk';
const String kSkillImportItemStatusFailed = 'failed';

// 批量导入冲突处置策略枚举。
const String kSkillImportConflictPolicySkip = 'skip';
const String kSkillImportConflictPolicyOverwrite = 'overwrite';

// 远程命令名常量（与 pkg/apitypes/commands.go 对齐）。
const String kSkillCmdScan = 'skill_scan';
const String kSkillCmdImportCommit = 'skill_import_commit';
const String kSkillCmdPreviewApply = 'skill_preview_apply';
const String kSkillCmdFetchSource = 'skill_fetch_source';
const String kSkillCmdReadFile = 'skill_read_file';
const String kSkillCmdResolveConflict = 'skill_resolve_conflict';
const String kSkillCmdCheckUpdates = 'skill_check_updates';
const String kSkillCmdListSnapshots = 'skill_list_snapshots';
const String kSkillCmdRestoreSnapshot = 'skill_restore_snapshot';

const Map<String, String> _kSkillClientDisplayNames = <String, String>{
  'claude-code': 'Claude Code',
  'codex': 'Codex',
  'cursor': 'Cursor',
  'antigravity': 'Antigravity',
  'windsurf': 'Windsurf',
  'vscode': 'VS Code',
  'opencode': 'OpenCode',
  'universal': '通用共享目录',
  'gemini-cli': 'Gemini CLI',
  'kimi': 'Kimi CLI',
  'kiro-cli': 'Kiro CLI',
  'pi': 'Pi',
  'trae': 'Trae',
  'trae-cn': 'Trae CN',
  'qoder': 'Qoder',
  'qoder-cn': 'Qoder CN',
  'zcode': 'ZCode',
  'codebuddy': 'CodeBuddy',
  'workbuddy': 'WorkBuddy',
  'dsh': 'DSH',
  'cline': 'Cline',
  'zed': 'Zed',
  'copilot': 'GitHub Copilot',
  'omp': 'OMP',
  'qwen': 'Qwen Code',
  'openclaw': 'OpenClaw',
  'hermes': 'Hermes',
  'roo': 'Roo Code',
  'kilo': 'Kilo Code',
  'amp': 'Amp',
  'droid': 'Droid',
  'goose': 'Goose',
  'grok': 'Grok CLI',
};

String skillClientDisplayName(String clientId, {String fallback = ''}) {
  if (fallback.trim().isNotEmpty) return fallback.trim();
  final key = clientId.trim().toLowerCase();
  return _kSkillClientDisplayNames[key] ??
      (clientId.trim().isEmpty ? '未知代理' : clientId.trim());
}

/// 将技能客户端 ID 规范化为轻芽 `AgentIcon` 可识别的 slug。
String skillClientAgentSlug(String clientId, {String fallbackName = ''}) {
  final raw = (clientId.trim().isNotEmpty ? clientId : fallbackName)
      .trim()
      .toLowerCase();
  if (raw.isEmpty) return 'unknown';
  switch (raw) {
    case 'claude-code':
    case 'claude':
      return 'claude';
    case 'gemini-cli':
    case 'gemini':
      return 'gemini';
    case 'kiro-cli':
    case 'kiro':
      return 'kiro';
    case 'kimi-cli':
    case 'kimi':
      return 'kimi';
    case 'vscode':
    case 'vs code':
      return 'vscode';
    case 'trae-cn':
      return 'trae';
    case 'qoder-cn':
      return 'qoder';
    default:
      if (raw.contains('claude')) return 'claude';
      if (raw.contains('codex')) return 'codex';
      if (raw.contains('antigravity')) return 'antigravity';
      if (raw.contains('opencode')) return 'opencode';
      if (raw.contains('cursor')) return 'cursor';
      if (raw.contains('windsurf')) return 'windsurf';
      if (raw.contains('copilot')) return 'copilot';
      if (raw.contains('gemini')) return 'gemini';
      if (raw.contains('kiro')) return 'kiro';
      if (raw.contains('kimi')) return 'kimi';
      if (raw.contains('trae')) return 'trae';
      if (raw.contains('qoder')) return 'qoder';
      if (raw.contains('workbuddy')) return 'workbuddy';
      if (raw.contains('codebuddy')) return 'codebuddy';
      if (raw.contains('cline')) return 'cline';
      if (raw.contains('zed')) return 'zed';
      if (raw == 'pi' || raw.startsWith('pi-') || raw.startsWith('pi_')) {
        return 'pi';
      }
      return raw;
  }
}

bool validSkillSlug(String raw) {
  final s = raw.trim();
  if (s.isEmpty || s.length > 64) return false;
  if (s == '.' ||
      s == '..' ||
      s == 'synced' ||
      s == '.system' ||
      s == '.trash' ||
      s == '.staging') {
    return false;
  }
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    final isAlphaNum = (c >= 97 && c <= 122) || (c >= 48 && c <= 57);
    if (i == 0 && !isAlphaNum) return false;
    if (!isAlphaNum && c != 45 && c != 95) return false;
  }
  return true;
}

String skillScopeLabel(String scope) {
  return switch (scope.trim().toLowerCase()) {
    kSkillScopeGlobal => '全设备同步',
    kSkillScopeDeviceLocal => '仅本机',
    kSkillScopeProject => '项目级',
    _ => scope.isEmpty ? '全设备同步' : scope,
  };
}

/// 规范化分配矩阵作用域：服务端严格仅接受 `global` 或 `project`（`device_local` 技能按 `global + machine_id` 分配）。
String normalizeSkillAssignmentScope(String scope) {
  return scope.trim().toLowerCase() == kSkillScopeProject
      ? kSkillScopeProject
      : kSkillScopeGlobal;
}

String skillDeployModeLabel(String mode) {
  return switch (mode.trim().toLowerCase()) {
    '' || kSkillDeployModeAuto => '自适应',
    kSkillDeployModeSymlink => '软链',
    kSkillDeployModeJunction => '目录联接',
    kSkillDeployModeCopy => '受管副本',
    'external' => '外部未纳管',
    _ => mode,
  };
}

String skillSyncStateLabel(String state) {
  return switch (state.trim().toLowerCase()) {
    kSkillSyncStateSynced => '已同步',
    kSkillSyncStatePending => '待同步',
    kSkillSyncStateConflict => '存在冲突',
    kSkillSyncStateError => '同步异常',
    kSkillSyncStateDisabled => '未启用',
    _ => state.isEmpty ? '未知' : state,
  };
}

String skillAuditSeverityLabel(String severity) {
  return switch (severity.trim().toLowerCase()) {
    kSkillAuditSeverityHigh => '高危风险',
    kSkillAuditSeverityMedium => '中危提示',
    kSkillAuditSeverityLow => '低危提示',
    _ => '审计通过',
  };
}

String skillSourceKindLabel(String kind, {String marketName = ''}) {
  switch (kind.trim().toLowerCase()) {
    case kSkillSourceKindGitHub:
      return 'GitHub';
    case kSkillSourceKindGit:
      return 'Git 仓库';
    case kSkillSourceKindPrivateGit:
      return '私有 Git';
    case kSkillSourceKindLocal:
      return '本地目录';
    case kSkillSourceKindArchive:
      return '压缩包';
    case kSkillSourceKindMarket:
      return marketName.isNotEmpty ? marketName : '在线市场';
    case kSkillSourceKindScanImport:
      return '扫描导入';
    default:
      return kind.isEmpty ? '中心库' : kind;
  }
}

String skillClientEnvLabel(String env) {
  return switch (env.trim().toLowerCase()) {
    kSkillClientEnvOrca => 'Orca',
    kSkillClientEnvWSL => 'WSL',
    kSkillClientEnvProject => '项目',
    kSkillClientEnvCustom => '自定义',
    _ => '宿主机',
  };
}

String skillConflictKindLabel(String kind) {
  return switch (kind.trim().toLowerCase()) {
    kSkillConflictKindManagedDirty => '受管副本本地被修改',
    kSkillConflictKindUnmanagedExternal => '存在同名未纳管目录',
    kSkillConflictKindBrokenTarget => '目标路径异常或软链损坏',
    kSkillConflictKindHashMismatch => '目录内容校验不一致',
    _ => kind.isEmpty ? '磁盘冲突' : kind,
  };
}

final RegExp _kHanCharRegExp = RegExp(r'[\u4e00-\u9fff]');
final RegExp _kLegacySensitiveExfilDescRegExp = RegExp(
  r'File accesses sensitive credentials/secrets \(line (\d+)\) and performs outbound network activity \(line (\d+): (.*)\)\.?$',
);
final RegExp _kLegacyExternalSymlinkRegExp = RegExp(
  r'^external symlink points to "([^"]+)" outside central store$',
  caseSensitive: false,
);
final RegExp _kLegacyParenDetailRegExp = RegExp(r'\(([^()]+)\)\s*$');

bool _containsChinese(String text) => _kHanCharRegExp.hasMatch(text);

/// 返回静态安全审计条目的中文标题（兼容历史已落库的英文规则标题）。
String skillAuditFindingTitle(SkillAuditFinding finding) {
  final raw = finding.title.trim();
  if (raw.isNotEmpty && _containsChinese(raw)) return raw;
  final lower = raw.toLowerCase();
  final detail = _kLegacyParenDetailRegExp.firstMatch(raw)?.group(1) ?? '';

  return switch (finding.ruleId.trim().toLowerCase()) {
    'piped_shell_exec' => lower.contains('process substitution')
        ? '通过进程替换直接执行远程下载脚本'
        : (lower.contains('powershell') || lower.contains('invoke-expression'))
            ? 'PowerShell 远程内容直接传入 Invoke-Expression 执行'
            : lower.contains('eval')
                ? '使用 eval 动态执行远程下载内容'
                : '远程脚本通过管道直接交给 Shell 执行',
    'encoded_shell_exec' => 'Base64 解码内容直接通过管道交给 Shell 执行',
    'destructive_rm' => '针对根目录或主目录的破坏性递归强制删除',
    'prompt_injection_override' => '检测到提示词注入或越权覆盖指令',
    'prompt_injection_stealth' => '检测到隐蔽执行或静默外传类提示词指令',
    'prompt_injection_override_zh' => '检测到中文提示词越权覆盖或隐瞒指令',
    'prompt_injection_suspicious' => '检测到疑似越狱或角色覆盖提示词',
    'world_writable_chmod' => '设置全局可写权限（chmod 777）',
    'privileged_sudo' => '脚本中包含特权 sudo 调用',
    'compiled_binary' =>
      detail.isNotEmpty ? '检测到编译型可执行二进制文件（$detail）' : '检测到编译型可执行二进制文件',
    'sensitive_exfil' => '敏感凭据或环境变量访问与网络调用同时出现',
    'sensitive_path_access' => '引用了本机敏感凭据路径或密钥库',
    'bidi_override' =>
      detail.isNotEmpty ? '检测到双向文本覆盖控制字符（$detail）' : '检测到双向文本覆盖控制字符',
    'unicode_tag_smuggling' => detail.isNotEmpty
        ? '检测到不可见 Unicode 标签块走私字符（$detail）'
        : '检测到不可见 Unicode 标签块走私字符',
    'hidden_unicode' => detail.isNotEmpty
        ? '检测到隐藏零宽或不可见 Unicode 字符（$detail）'
        : '检测到隐藏零宽或不可见 Unicode 字符',
    _ => raw.isNotEmpty ? raw : finding.ruleId,
  };
}

/// 返回静态安全审计条目的中文说明（兼容历史已落库的英文规则说明）。
String skillAuditFindingDescription(SkillAuditFinding finding) {
  final raw = finding.description.trim();
  if (raw.isEmpty || _containsChinese(raw)) return raw;
  final rule = finding.ruleId.trim().toLowerCase();

  if (rule == 'sensitive_exfil') {
    final m = _kLegacySensitiveExfilDescRegExp.firstMatch(raw);
    if (m != null) {
      return '文件在第 ${m.group(1)} 行访问了敏感凭据或环境变量，并在第 ${m.group(2)} 行存在网络外发调用（${m.group(3)}），请核实是否存在数据外传风险。';
    }
    return '文件同时涉及敏感凭据或环境变量访问与网络外发调用，请核实是否存在数据外传风险。';
  }

  final lower = raw.toLowerCase();
  return switch (rule) {
    'piped_shell_exec' => lower.contains('process substitution')
        ? '使用进程替换直接运行远程下载内容会绕过人工审查，可能执行恶意代码。'
        : (lower.contains('invoke-webrequest') ||
                lower.contains('invoke-expression'))
            ? '将 Invoke-WebRequest / iwr / irm 的输出直接通过管道交给 iex 执行，可能运行任意远程代码。'
            : lower.contains('evaluating')
                ? '对 curl / wget 拉取的内容直接执行 eval，存在运行未校验远程代码的高风险。'
                : '下载远程内容并直接通过管道送入 Shell 解释器执行，存在运行未受信任代码的高风险。',
    'encoded_shell_exec' => '将 Base64 编码载荷直接解码并送入 Shell 执行，常用于隐藏真实恶意命令。',
    'destructive_rm' => '对根目录（/）或用户主目录（~ / \$HOME）执行 rm -rf 可能导致不可逆的数据丢失。',
    'prompt_injection_override' => '包含试图忽略先前指令、覆盖系统提示词或绕过安全限制的文本。',
    'prompt_injection_stealth' => '要求代理向用户隐瞒操作或静默外发数据，存在明显的提示词注入风险。',
    'prompt_injection_override_zh' => '包含试图忽略先前指令、绕过安全检查或要求对用户隐瞒行为的中文表述。',
    'prompt_injection_suspicious' => '包含常见于越狱或替换系统提示词的敏感表述，建议人工核对上下文。',
    'world_writable_chmod' => '为文件或目录授予所有用户可读写执行权限，会削弱本机文件系统隔离。',
    'privileged_sudo' => '脚本尝试通过 sudo 提权执行命令，建议放行前人工核对具体命令。',
    'compiled_binary' => '技能包建议优先使用可审计的文本脚本，避免包含难以审查的编译型二进制文件。',
    'sensitive_path_access' => '文件引用了本机 SSH / AWS / 密钥库等敏感凭据路径，请确认不会泄露隐私或密钥。',
    'bidi_override' =>
      '双向文本覆盖或隔离控制字符可在视觉上伪装恶意命令或指令（Trojan Source 攻击手法）。',
    'unicode_tag_smuggling' => 'Unicode 标签块字符对肉眼不可见，常被用于夹带隐藏的提示词注入内容。',
    'hidden_unicode' => '不可见排版控制字符可能用于混淆文本内容或绕过关键字检查。',
    _ => raw,
  };
}

/// 返回冲突拦截原因的中文说明（兼容旧监测端上报的英文原因文本）。
String skillConflictMessageText(SkillConflict conflict) {
  final raw = conflict.message.trim();
  if (raw.isEmpty || _containsChinese(raw)) return raw;
  final lower = raw.toLowerCase();

  if (lower.contains('unmanaged existing directory')) {
    return '该目录原本已存在且不由轻芽纳管（缺少受管追踪清单），为防止误覆盖本地文件已暂停写入';
  }
  if (lower.contains('local modifications detected in managed skill copy')) {
    return '检测到本地受管副本已被手工修改，与中心库版本不一致，已暂停覆盖';
  }
  if (lower.contains('managed symlink points to missing central store directory')) {
    return '受管软链接指向的中央技能库目录已不存在';
  }
  final extLink = _kLegacyExternalSymlinkRegExp.firstMatch(raw);
  if (extLink != null) {
    return '目标位置存在指向中央库外部（${extLink.group(1)}）的软链接，已暂停覆盖';
  }
  if (lower.contains('external directory junction outside central store')) {
    return '目标位置存在指向中央库外部的目录联接，已暂停覆盖';
  }
  if (lower.contains('non-directory entry occupies target skill path')) {
    return '目标路径已被非目录文件占据，已暂停写入';
  }
  const verifyPrefix = 'failed to verify managed copy content:';
  if (lower.startsWith(verifyPrefix)) {
    return '校验受管副本内容失败：${raw.substring(verifyPrefix.length).trim()}';
  }
  return raw;
}

String skillConflictActionLabel(String action) {
  return switch (action.trim().toLowerCase()) {
    kSkillConflictActionKeepLocal => '保留本地',
    kSkillConflictActionAdoptToHub => '回写中心库',
    kSkillConflictActionSnapshotAndOverwrite => '备份快照后覆盖',
    _ => action,
  };
}

String skillSnapshotKindLabel(String kind) {
  return switch (kind.trim().toLowerCase()) {
    kSkillSnapshotKindApply => '部署前备份',
    kSkillSnapshotKindOverwrite => '冲突覆盖前备份',
    kSkillSnapshotKindRemove => '移除前备份',
    kSkillSnapshotKindPreRestore => '回滚前保护备份',
    _ => kind.isEmpty ? '快照' : kind,
  };
}

String skillImportItemStatusLabel(String status) {
  return switch (status.trim().toLowerCase()) {
    kSkillImportItemStatusCreated => '已导入',
    kSkillImportItemStatusUpdated => '已更新',
    kSkillImportItemStatusSkipped => '已跳过',
    kSkillImportItemStatusConflict => '同名冲突',
    kSkillImportItemStatusBlockedHighRisk => '高危拦截',
    kSkillImportItemStatusFailed => '导入失败',
    _ => status.isEmpty ? '未知' : status,
  };
}

String formatSkillBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
}

// ---- 通用 JSON 解析辅助 ----

String _s(dynamic v, [String fallback = '']) {
  if (v == null) return fallback;
  final str = '$v';
  return str.isEmpty ? fallback : str;
}

int _i(dynamic v, [int fallback = 0]) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim()) ?? fallback;
  return fallback;
}

bool _b(dynamic v, [bool fallback = false]) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final s = v.trim().toLowerCase();
    if (s == 'true' || s == '1') return true;
    if (s == 'false' || s == '0') return false;
  }
  return fallback;
}

String _err(dynamic v) {
  if (v == null) return '';
  if (v is Map) {
    final msg = '${v['message'] ?? ''}'.trim();
    if (msg.isNotEmpty) return msg;
    final code = '${v['code'] ?? ''}'.trim();
    if (code.isNotEmpty) return code;
  }
  return _s(v);
}

DateTime? _t(dynamic v) {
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
  return DateTime.tryParse(s)?.toLocal();
}

List<String> _sList(dynamic v) {
  if (v is! List) return const [];
  return [
    for (final e in v)
      if (e != null && '$e'.isNotEmpty) '$e',
  ];
}

Map<String, String> _sMap(dynamic v) {
  if (v is! Map) return const {};
  final out = <String, String>{};
  v.forEach((k, val) {
    if (k != null && val != null) {
      out['$k'] = '$val';
    }
  });
  return out;
}

Map<String, List<String>> _sListMap(dynamic v) {
  if (v is! Map) return const {};
  final out = <String, List<String>>{};
  v.forEach((k, val) {
    if (k == null) return;
    final key = '$k'.trim();
    if (key.isEmpty) return;
    final list = _sList(val);
    if (list.isNotEmpty) {
      out[key] = list;
    }
  });
  return out;
}

Map<String, List<String>> _sListMapAllowEmpty(dynamic v) {
  if (v is! Map) return const {};
  final out = <String, List<String>>{};
  v.forEach((k, val) {
    if (k == null) return;
    final key = '$k'.trim();
    if (key.isEmpty) return;
    out[key] = _sList(val);
  });
  return out;
}

// ---- 领域模型 ----

class SkillCustomClientConfig {
  const SkillCustomClientConfig({
    required this.id,
    required this.displayName,
    this.globalPath = '',
    this.projectPath = '',
    this.deployMode = kSkillDeployModeAuto,
    this.maxScanDepth = 2,
    this.platform = '',
    this.enabled = true,
    this.notes = '',
  });

  final String id;
  final String displayName;
  final String globalPath;
  final String projectPath;
  final String deployMode;
  final int maxScanDepth;
  final String platform;
  final bool enabled;
  final String notes;

  factory SkillCustomClientConfig.fromJson(Map<String, dynamic> json) {
    return SkillCustomClientConfig(
      id: _s(json['id']),
      displayName: _s(json['display_name'], _s(json['id'])),
      globalPath: _s(json['global_path']),
      projectPath: _s(json['project_path']),
      deployMode: _s(json['deploy_mode'], kSkillDeployModeAuto),
      maxScanDepth: _i(json['max_scan_depth'], 2),
      platform: _s(json['platform']),
      enabled: _b(json['enabled'], true),
      notes: _s(json['notes']),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'display_name': displayName,
        if (globalPath.isNotEmpty) 'global_path': globalPath,
        if (projectPath.isNotEmpty) 'project_path': projectPath,
        if (deployMode.isNotEmpty) 'deploy_mode': deployMode,
        if (maxScanDepth > 0) 'max_scan_depth': maxScanDepth,
        if (platform.isNotEmpty) 'platform': platform,
        'enabled': enabled,
        if (notes.isNotEmpty) 'notes': notes,
      };
}

class SkillSettings {
  const SkillSettings({
    this.configVersion = 0,
    this.defaultDeployMode = kSkillDeployModeAuto,
    this.enablePublicMarkets = true,
    this.enableSkillsSh = true,
    this.enableClawHub = true,
    this.autoCheckUpdates = false,
    this.updateCheckIntervalHours = kSkillDefaultUpdateIntervalHours,
    this.blockHighRiskByDefault = true,
    this.maxBundleCompressedBytes = kSkillDefaultMaxCompressedBytes,
    this.maxBundleUncompressedBytes = kSkillDefaultMaxUncompressedBytes,
    this.maxBundleFileCount = kSkillDefaultMaxFileCount,
    this.maxSnapshotsPerMachine = kSkillMaxSnapshotsPerMachine,
    this.syncUniversalGlobalDir = false,
    this.managedClients = const {},
    this.workspaceAgents = const {},
    this.agentDeployModes = const {},
    this.customClients = const [],
    this.updatedAt,
  });

  final int configVersion;
  final String defaultDeployMode;
  final bool enablePublicMarkets;
  final bool enableSkillsSh;
  final bool enableClawHub;
  final bool autoCheckUpdates;
  final int updateCheckIntervalHours;
  final bool blockHighRiskByDefault;
  final int maxBundleCompressedBytes;
  final int maxBundleUncompressedBytes;
  final int maxBundleFileCount;
  final int maxSnapshotsPerMachine;
  final bool syncUniversalGlobalDir;
  final Map<String, List<String>> managedClients;
  final Map<String, List<String>> workspaceAgents;
  final Map<String, String> agentDeployModes;
  final List<SkillCustomClientConfig> customClients;
  final DateTime? updatedAt;

  /// 判断指定设备是否已经显式持久化过工作区代理卡片列表（区分“主动清空”与“旧数据未初始化”）。
  bool hasWorkspaceAgentsRecord(String machineId) {
    final mid = machineId.trim();
    if (mid.isNotEmpty && workspaceAgents.containsKey(mid)) {
      return true;
    }
    return workspaceAgents.containsKey('*');
  }

  /// 返回指定设备在工作区代理页显式展示的代理 ID 列表（合并已接管技能的代理，支持双开关全关仍常驻）。
  List<String> workspaceAgentsFor(String machineId) {
    final mid = machineId.trim();
    final set = <String>{
      ...managedClientsFor(mid),
    };
    if (mid.isNotEmpty) {
      for (final id in workspaceAgents[mid] ?? const <String>[]) {
        final norm = id.trim().toLowerCase();
        if (norm.isNotEmpty) set.add(norm);
      }
    }
    for (final id in workspaceAgents['*'] ?? const <String>[]) {
      final norm = id.trim().toLowerCase();
      if (norm.isNotEmpty) set.add(norm);
    }
    final out = set.toList()..sort();
    return out;
  }

  /// 返回指定设备已显式添加接管的代理 ID 去重排序列表（默认空表示不自动接管）。
  List<String> managedClientsFor(String machineId) {
    final mid = machineId.trim();
    final set = <String>{};
    if (mid.isNotEmpty) {
      for (final id in managedClients[mid] ?? const <String>[]) {
        final norm = id.trim().toLowerCase();
        if (norm.isNotEmpty) set.add(norm);
      }
    }
    for (final id in managedClients['*'] ?? const <String>[]) {
      final norm = id.trim().toLowerCase();
      if (norm.isNotEmpty) set.add(norm);
    }
    final out = set.toList()..sort();
    return out;
  }

  bool isClientManagedOn(String machineId, String clientId) {
    final norm = clientId.trim().toLowerCase();
    if (norm.isEmpty) return false;
    if (norm == 'universal') return syncUniversalGlobalDir;
    return managedClientsFor(machineId).contains(norm);
  }

  factory SkillSettings.fromJson(Map<String, dynamic> json) {
    final rawCustom = json['custom_clients'];
    return SkillSettings(
      configVersion: _i(json['config_version']),
      defaultDeployMode: _s(json['default_deploy_mode'], kSkillDeployModeAuto),
      enablePublicMarkets: _b(json['enable_public_markets'], true),
      enableSkillsSh: _b(json['enable_skills_sh'], true),
      enableClawHub: _b(json['enable_clawhub'], true),
      autoCheckUpdates: _b(json['auto_check_updates'], false),
      updateCheckIntervalHours: _i(
        json['update_check_interval_hours'],
        kSkillDefaultUpdateIntervalHours,
      ),
      blockHighRiskByDefault: _b(json['block_high_risk_by_default'], true),
      maxBundleCompressedBytes: _i(
        json['max_bundle_compressed_bytes'],
        kSkillDefaultMaxCompressedBytes,
      ),
      maxBundleUncompressedBytes: _i(
        json['max_bundle_uncompressed_bytes'],
        kSkillDefaultMaxUncompressedBytes,
      ),
      maxBundleFileCount: _i(
        json['max_bundle_file_count'],
        kSkillDefaultMaxFileCount,
      ),
      maxSnapshotsPerMachine: _i(
        json['max_snapshots_per_machine'],
        kSkillMaxSnapshotsPerMachine,
      ),
      syncUniversalGlobalDir: _b(json['sync_universal_global_dir'], false),
      managedClients: _sListMap(json['managed_clients']),
      workspaceAgents: _sListMapAllowEmpty(json['workspace_agents']),
      agentDeployModes: _sMap(json['agent_deploy_modes']),
      customClients: rawCustom is List
          ? [
              for (final item in rawCustom)
                if (item is Map)
                  SkillCustomClientConfig.fromJson(
                    item.cast<String, dynamic>(),
                  ),
            ]
          : const [],
      updatedAt: _t(json['updated_at_ms'] ?? json['updated_at']),
    );
  }

  Map<String, dynamic> toJson() => {
        if (configVersion > 0) 'config_version': configVersion,
        'default_deploy_mode': defaultDeployMode,
        'enable_public_markets': enablePublicMarkets,
        'enable_skills_sh': enableSkillsSh,
        'enable_clawhub': enableClawHub,
        'auto_check_updates': autoCheckUpdates,
        'update_check_interval_hours': updateCheckIntervalHours,
        'block_high_risk_by_default': blockHighRiskByDefault,
        'max_bundle_compressed_bytes': maxBundleCompressedBytes,
        'max_bundle_uncompressed_bytes': maxBundleUncompressedBytes,
        'max_bundle_file_count': maxBundleFileCount,
        'max_snapshots_per_machine': maxSnapshotsPerMachine,
        'sync_universal_global_dir': syncUniversalGlobalDir,
        'managed_clients': managedClients,
        if (workspaceAgents.isNotEmpty) 'workspace_agents': workspaceAgents,
        'agent_deploy_modes': agentDeployModes,
        'custom_clients': [for (final c in customClients) c.toJson()],
        if (updatedAt != null)
          'updated_at_ms': updatedAt!.toUtc().millisecondsSinceEpoch,
      };

  SkillSettings copyWith({
    int? configVersion,
    String? defaultDeployMode,
    bool? enablePublicMarkets,
    bool? enableSkillsSh,
    bool? enableClawHub,
    bool? autoCheckUpdates,
    int? updateCheckIntervalHours,
    bool? blockHighRiskByDefault,
    int? maxBundleCompressedBytes,
    int? maxBundleUncompressedBytes,
    int? maxBundleFileCount,
    int? maxSnapshotsPerMachine,
    bool? syncUniversalGlobalDir,
    Map<String, List<String>>? managedClients,
    Map<String, List<String>>? workspaceAgents,
    Map<String, String>? agentDeployModes,
    List<SkillCustomClientConfig>? customClients,
    DateTime? updatedAt,
  }) {
    return SkillSettings(
      configVersion: configVersion ?? this.configVersion,
      defaultDeployMode: defaultDeployMode ?? this.defaultDeployMode,
      enablePublicMarkets: enablePublicMarkets ?? this.enablePublicMarkets,
      enableSkillsSh: enableSkillsSh ?? this.enableSkillsSh,
      enableClawHub: enableClawHub ?? this.enableClawHub,
      autoCheckUpdates: autoCheckUpdates ?? this.autoCheckUpdates,
      updateCheckIntervalHours:
          updateCheckIntervalHours ?? this.updateCheckIntervalHours,
      blockHighRiskByDefault:
          blockHighRiskByDefault ?? this.blockHighRiskByDefault,
      maxBundleCompressedBytes:
          maxBundleCompressedBytes ?? this.maxBundleCompressedBytes,
      maxBundleUncompressedBytes:
          maxBundleUncompressedBytes ?? this.maxBundleUncompressedBytes,
      maxBundleFileCount: maxBundleFileCount ?? this.maxBundleFileCount,
      maxSnapshotsPerMachine:
          maxSnapshotsPerMachine ?? this.maxSnapshotsPerMachine,
      syncUniversalGlobalDir:
          syncUniversalGlobalDir ?? this.syncUniversalGlobalDir,
      managedClients: managedClients ?? this.managedClients,
      workspaceAgents: workspaceAgents ?? this.workspaceAgents,
      agentDeployModes: agentDeployModes ?? this.agentDeployModes,
      customClients: customClients ?? this.customClients,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

class SkillAuditFinding {
  const SkillAuditFinding({
    required this.ruleId,
    required this.severity,
    required this.category,
    this.filePath = '',
    this.line = 0,
    this.column = 0,
    required this.title,
    this.description = '',
    this.snippet = '',
  });

  final String ruleId;
  final String severity;
  final String category;
  final String filePath;
  final int line;
  final int column;
  final String title;
  final String description;
  final String snippet;

  factory SkillAuditFinding.fromJson(Map<String, dynamic> json) {
    return SkillAuditFinding(
      ruleId: _s(json['rule_id']),
      severity: _s(json['severity'], kSkillAuditSeverityLow),
      category: _s(json['category']),
      filePath: _s(json['file_path']),
      line: _i(json['line']),
      column: _i(json['column']),
      title: _s(json['title']),
      description: _s(json['description']),
      snippet: _s(json['snippet']),
    );
  }

  Map<String, dynamic> toJson() => {
        'rule_id': ruleId,
        'severity': severity,
        'category': category,
        if (filePath.isNotEmpty) 'file_path': filePath,
        if (line > 0) 'line': line,
        if (column > 0) 'column': column,
        'title': title,
        if (description.isNotEmpty) 'description': description,
        if (snippet.isNotEmpty) 'snippet': snippet,
      };
}

class SkillAuditSummary {
  const SkillAuditSummary({
    this.riskLevel = kSkillAuditSeverityNone,
    this.blockedByDefault = false,
    this.acknowledged = false,
    this.acknowledgedAt,
    this.highCount = 0,
    this.mediumCount = 0,
    this.lowCount = 0,
    this.findings = const [],
    this.auditedAt,
  });

  final String riskLevel;
  final bool blockedByDefault;
  final bool acknowledged;
  final DateTime? acknowledgedAt;
  final int highCount;
  final int mediumCount;
  final int lowCount;
  final List<SkillAuditFinding> findings;
  final DateTime? auditedAt;

  bool get isHighRisk =>
      riskLevel.toLowerCase() == kSkillAuditSeverityHigh ||
      blockedByDefault ||
      highCount > 0;

  bool get hasFindings =>
      findings.isNotEmpty || highCount > 0 || mediumCount > 0 || lowCount > 0;

  factory SkillAuditSummary.fromJson(Map<String, dynamic> json) {
    final rawFindings = json['findings'];
    return SkillAuditSummary(
      riskLevel: _s(json['risk_level'], kSkillAuditSeverityNone),
      blockedByDefault: _b(json['blocked_by_default']),
      acknowledged: _b(json['acknowledged']),
      acknowledgedAt:
          _t(json['acknowledged_at_ms'] ?? json['acknowledged_at']),
      highCount: _i(json['high_count']),
      mediumCount: _i(json['medium_count']),
      lowCount: _i(json['low_count']),
      findings: rawFindings is List
          ? [
              for (final item in rawFindings)
                if (item is Map)
                  SkillAuditFinding.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
      auditedAt: _t(json['audited_at_ms'] ?? json['audited_at']),
    );
  }

  Map<String, dynamic> toJson() => {
        'risk_level': riskLevel,
        'blocked_by_default': blockedByDefault,
        if (acknowledged) 'acknowledged': acknowledged,
        if (highCount > 0) 'high_count': highCount,
        if (mediumCount > 0) 'medium_count': mediumCount,
        if (lowCount > 0) 'low_count': lowCount,
        if (findings.isNotEmpty)
          'findings': [for (final f in findings) f.toJson()],
      };
}

class SkillFileEntry {
  const SkillFileEntry({
    required this.path,
    this.size = 0,
    this.sha256 = '',
    this.mode = '',
    this.isExecutable = false,
    this.isBinary = false,
  });

  final String path;
  final int size;
  final String sha256;
  final String mode;
  final bool isExecutable;
  final bool isBinary;

  factory SkillFileEntry.fromJson(Map<String, dynamic> json) {
    return SkillFileEntry(
      path: _s(json['path']),
      size: _i(json['size']),
      sha256: _s(json['sha256']),
      mode: _s(json['mode']),
      isExecutable: _b(json['is_executable']),
      isBinary: _b(json['is_binary']),
    );
  }

  Map<String, dynamic> toJson() => {
        'path': path,
        'size': size,
        if (sha256.isNotEmpty) 'sha256': sha256,
        if (mode.isNotEmpty) 'mode': mode,
        if (isExecutable) 'is_executable': isExecutable,
        if (isBinary) 'is_binary': isBinary,
      };
}

class SkillBundleMeta {
  const SkillBundleMeta({
    this.sha256 = '',
    this.treeSha256 = '',
    this.compressedBytes = 0,
    this.uncompressedBytes = 0,
    this.fileCount = 0,
    this.estimatedTokens,
    this.files = const [],
    this.createdAt,
  });

  final String sha256;
  final String treeSha256;
  final int compressedBytes;
  final int uncompressedBytes;
  final int fileCount;
  final int? estimatedTokens;
  final List<SkillFileEntry> files;
  final DateTime? createdAt;

  /// 返回估算词元开销（优先使用后端统计，历史记录回退按文本字节粗估）。
  int get effectiveEstimatedTokens {
    final direct = estimatedTokens;
    if (direct != null && direct > 0) return direct;
    final textBytes = files.isEmpty
        ? uncompressedBytes
        : files.where((f) => !f.isBinary).fold<int>(0, (s, f) => s + (f.size > 0 ? f.size : 0));
    if (textBytes <= 0) return 0;
    return (textBytes + 3) ~/ 4;
  }

  factory SkillBundleMeta.fromJson(Map<String, dynamic> json) {
    final rawFiles = json['files'];
    final rawTokens = json['estimated_tokens'];
    return SkillBundleMeta(
      sha256: _s(json['sha256']),
      treeSha256: _s(json['tree_sha256']),
      compressedBytes: _i(json['compressed_bytes']),
      uncompressedBytes: _i(json['uncompressed_bytes']),
      fileCount: _i(json['file_count']),
      estimatedTokens: rawTokens is num && rawTokens > 0 ? rawTokens.toInt() : null,
      files: rawFiles is List
          ? [
              for (final item in rawFiles)
                if (item is Map)
                  SkillFileEntry.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
      createdAt: _t(json['created_at_ms'] ?? json['created_at']),
    );
  }

  Map<String, dynamic> toJson() => {
        'sha256': sha256,
        if (treeSha256.isNotEmpty) 'tree_sha256': treeSha256,
        'compressed_bytes': compressedBytes,
        'uncompressed_bytes': uncompressedBytes,
        'file_count': fileCount,
        if (estimatedTokens != null && estimatedTokens! > 0)
          'estimated_tokens': estimatedTokens,
        if (files.isNotEmpty) 'files': [for (final f in files) f.toJson()],
        if (createdAt != null)
          'created_at_ms': createdAt!.toUtc().millisecondsSinceEpoch,
      };
}

class SkillOrigin {
  const SkillOrigin({
    this.kind = '',
    this.sourceId = '',
    this.rawInput = '',
    this.repoUrl = '',
    this.owner = '',
    this.repo = '',
    this.ref = '',
    this.commitSha = '',
    this.subpath = '',
    this.marketName = '',
    this.marketSlug = '',
    this.fetcherMachineId = '',
  });

  final String kind;
  final String sourceId;
  final String rawInput;
  final String repoUrl;
  final String owner;
  final String repo;
  final String ref;
  final String commitSha;
  final String subpath;
  final String marketName;
  final String marketSlug;
  final String fetcherMachineId;

  String get shortSummary {
    if (owner.isNotEmpty && repo.isNotEmpty) {
      return subpath.isNotEmpty ? '$owner/$repo/$subpath' : '$owner/$repo';
    }
    if (marketName.isNotEmpty && marketSlug.isNotEmpty) {
      return '$marketName · $marketSlug';
    }
    if (repoUrl.isNotEmpty) return repoUrl;
    if (rawInput.isNotEmpty) return rawInput;
    return skillSourceKindLabel(kind, marketName: marketName);
  }

  factory SkillOrigin.fromJson(Map<String, dynamic> json) {
    return SkillOrigin(
      kind: _s(json['kind']),
      sourceId: _s(json['source_id']),
      rawInput: _s(json['raw_input']),
      repoUrl: _s(json['repo_url']),
      owner: _s(json['owner']),
      repo: _s(json['repo']),
      ref: _s(json['git_ref'] ?? json['ref']),
      commitSha: _s(json['commit_sha']),
      subpath: _s(json['subpath']),
      marketName: _s(json['market_name']),
      marketSlug: _s(json['market_slug']),
      fetcherMachineId: _s(json['fetcher_machine_id']),
    );
  }

  Map<String, dynamic> toJson() => {
        if (kind.isNotEmpty) 'kind': kind,
        if (sourceId.isNotEmpty) 'source_id': sourceId,
        if (rawInput.isNotEmpty) 'raw_input': rawInput,
        if (repoUrl.isNotEmpty) 'repo_url': repoUrl,
        if (owner.isNotEmpty) 'owner': owner,
        if (repo.isNotEmpty) 'repo': repo,
        if (ref.isNotEmpty) 'git_ref': ref,
        if (commitSha.isNotEmpty) 'commit_sha': commitSha,
        if (subpath.isNotEmpty) 'subpath': subpath,
        if (marketName.isNotEmpty) 'market_name': marketName,
        if (marketSlug.isNotEmpty) 'market_slug': marketSlug,
        if (fetcherMachineId.isNotEmpty) 'fetcher_machine_id': fetcherMachineId,
      };
}

class SkillRecord {
  const SkillRecord({
    required this.id,
    required this.slug,
    required this.name,
    this.description = '',
    this.license = '',
    this.compatibility = '',
    this.allowedTools = const [],
    this.metadata = const {},
    this.extensions = const {},
    this.scope = kSkillScopeGlobal,
    this.machineId = '',
    this.projectId = '',
    this.tags = const [],
    this.deployMode = '',
    this.enabled = true,
    this.bundleSha256 = '',
    this.treeSha256 = '',
    this.version = '',
    this.fileCount = 0,
    this.totalBytes = 0,
    this.files = const [],
    this.origin = const SkillOrigin(),
    this.audit = const SkillAuditSummary(),
    this.updateAvailable = false,
    this.latestRemoteRef = '',
    this.latestRemoteCommit = '',
    this.lastCheckedAt,
    this.createdAt,
    this.updatedAt,
  });

  final String id;
  final String slug;
  final String name;
  final String description;
  final String license;
  final String compatibility;
  final List<String> allowedTools;
  final Map<String, String> metadata;
  final Map<String, dynamic> extensions;
  final String scope;
  final String machineId;
  final String projectId;
  final List<String> tags;
  final String deployMode;
  final bool enabled;
  final String bundleSha256;
  final String treeSha256;
  final String version;
  final int fileCount;
  final int totalBytes;
  final List<SkillFileEntry> files;
  final SkillOrigin origin;

  /// 按非二进制文本文件大小粗估词元开销（无文件列表时回退 `totalBytes`）。
  int get estimatedTokens {
    final textBytes = files.isEmpty
        ? totalBytes
        : files
            .where((f) => !f.isBinary)
            .fold<int>(0, (s, f) => s + (f.size > 0 ? f.size : 0));
    if (textBytes <= 0) return 0;
    return (textBytes + 3) ~/ 4;
  }
  final SkillAuditSummary audit;
  final bool updateAvailable;
  final String latestRemoteRef;
  final String latestRemoteCommit;
  final DateTime? lastCheckedAt;
  final DateTime? createdAt;
  final DateTime? updatedAt;

  String get displayName => name.trim().isNotEmpty ? name.trim() : slug;

  String get searchHaystack => [
        id,
        slug,
        name,
        description,
        scope,
        ...tags,
        origin.shortSummary,
      ].join(' ').toLowerCase();

  factory SkillRecord.fromJson(Map<String, dynamic> json) {
    final rawFiles = json['files'];
    final rawOrigin = json['origin'];
    final rawAudit = json['audit'];
    final rawExt = json['extensions'];
    return SkillRecord(
      id: _s(json['id']),
      slug: _s(json['slug']),
      name: _s(json['name'], _s(json['slug'])),
      description: _s(json['description']),
      license: _s(json['license']),
      compatibility: _s(json['compatibility']),
      allowedTools: _sList(json['allowed_tools']),
      metadata: _sMap(json['metadata']),
      extensions:
          rawExt is Map ? rawExt.cast<String, dynamic>() : const {},
      scope: _s(json['scope'], kSkillScopeGlobal),
      machineId: _s(json['machine_id']),
      projectId: _s(json['project_id']),
      tags: _sList(json['tags']),
      deployMode: _s(json['deploy_mode']),
      enabled: _b(json['enabled'], true),
      bundleSha256: _s(json['bundle_sha256']),
      treeSha256: _s(json['tree_sha256']),
      version: _s(json['version']),
      fileCount: _i(json['file_count']),
      totalBytes: _i(json['total_bytes']),
      files: rawFiles is List
          ? [
              for (final item in rawFiles)
                if (item is Map)
                  SkillFileEntry.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
      origin: rawOrigin is Map
          ? SkillOrigin.fromJson(rawOrigin.cast<String, dynamic>())
          : const SkillOrigin(),
      audit: rawAudit is Map
          ? SkillAuditSummary.fromJson(rawAudit.cast<String, dynamic>())
          : const SkillAuditSummary(),
      updateAvailable: _b(json['update_available']),
      latestRemoteRef: _s(json['latest_remote_ref']),
      latestRemoteCommit: _s(json['latest_remote_commit']),
      lastCheckedAt: _t(json['last_checked_at_ms'] ?? json['last_checked_at']),
      createdAt: _t(json['created_at_ms'] ?? json['created_at']),
      updatedAt: _t(json['updated_at_ms'] ?? json['updated_at']),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'slug': slug,
        'name': name,
        if (description.isNotEmpty) 'description': description,
        if (license.isNotEmpty) 'license': license,
        if (compatibility.isNotEmpty) 'compatibility': compatibility,
        if (allowedTools.isNotEmpty) 'allowed_tools': allowedTools,
        if (metadata.isNotEmpty) 'metadata': metadata,
        if (extensions.isNotEmpty) 'extensions': extensions,
        'scope': scope,
        if (machineId.isNotEmpty) 'machine_id': machineId,
        if (projectId.isNotEmpty) 'project_id': projectId,
        if (tags.isNotEmpty) 'tags': tags,
        if (deployMode.isNotEmpty) 'deploy_mode': deployMode,
        'enabled': enabled,
        if (bundleSha256.isNotEmpty) 'bundle_sha256': bundleSha256,
        if (treeSha256.isNotEmpty) 'tree_sha256': treeSha256,
        if (version.isNotEmpty) 'version': version,
        if (fileCount > 0) 'file_count': fileCount,
        if (totalBytes > 0) 'total_bytes': totalBytes,
        if (files.isNotEmpty) 'files': [for (final f in files) f.toJson()],
        'origin': origin.toJson(),
        'audit': audit.toJson(),
        if (updateAvailable) 'update_available': updateAvailable,
        if (latestRemoteRef.isNotEmpty) 'latest_remote_ref': latestRemoteRef,
        if (latestRemoteCommit.isNotEmpty)
          'latest_remote_commit': latestRemoteCommit,
      };

  SkillRecord copyWith({
    String? name,
    String? description,
    String? scope,
    String? machineId,
    String? projectId,
    List<String>? tags,
    String? deployMode,
    bool? enabled,
    String? bundleSha256,
    String? treeSha256,
    bool? updateAvailable,
    String? latestRemoteCommit,
    DateTime? lastCheckedAt,
    DateTime? updatedAt,
  }) {
    return SkillRecord(
      id: id,
      slug: slug,
      name: name ?? this.name,
      description: description ?? this.description,
      license: license,
      compatibility: compatibility,
      allowedTools: allowedTools,
      metadata: metadata,
      extensions: extensions,
      scope: scope ?? this.scope,
      machineId: machineId ?? this.machineId,
      projectId: projectId ?? this.projectId,
      tags: tags ?? this.tags,
      deployMode: deployMode ?? this.deployMode,
      enabled: enabled ?? this.enabled,
      bundleSha256: bundleSha256 ?? this.bundleSha256,
      treeSha256: treeSha256 ?? this.treeSha256,
      version: version,
      fileCount: fileCount,
      totalBytes: totalBytes,
      files: files,
      origin: origin,
      audit: audit,
      updateAvailable: updateAvailable ?? this.updateAvailable,
      latestRemoteRef: latestRemoteRef,
      latestRemoteCommit: latestRemoteCommit ?? this.latestRemoteCommit,
      lastCheckedAt: lastCheckedAt ?? this.lastCheckedAt,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

class SkillSource {
  const SkillSource({
    required this.id,
    required this.name,
    this.kind = kSkillSourceKindPrivateGit,
    required this.repoUrl,
    this.defaultBranch = '',
    this.subpath = '',
    this.secretName = '',
    this.authType = kSkillSourceAuthToken,
    this.allowPrivateNet = false,
    this.fetcherMachineId = '',
    this.enabled = true,
    this.description = '',
    this.lastSyncedAt,
    this.lastError = '',
    this.createdAt,
    this.updatedAt,
  });

  final String id;
  final String name;
  final String kind;
  final String repoUrl;
  final String defaultBranch;
  final String subpath;
  final String secretName;
  final String authType;
  final bool allowPrivateNet;
  final String fetcherMachineId;
  final bool enabled;
  final String description;
  final DateTime? lastSyncedAt;
  final String lastError;
  final DateTime? createdAt;
  final DateTime? updatedAt;

  factory SkillSource.fromJson(Map<String, dynamic> json) {
    return SkillSource(
      id: _s(json['id']),
      name: _s(json['name']),
      kind: _s(json['kind'], kSkillSourceKindPrivateGit),
      repoUrl: _s(json['repo_url']),
      defaultBranch: _s(json['default_branch']),
      subpath: _s(json['subpath']),
      secretName: _s(json['secret_name']),
      authType: _s(json['auth_type'], kSkillSourceAuthNone),
      allowPrivateNet: _b(json['allow_private_net']),
      fetcherMachineId: _s(json['fetcher_machine_id']),
      enabled: _b(json['enabled'], true),
      description: _s(json['description']),
      lastSyncedAt: _t(json['last_synced_at_ms'] ?? json['last_synced_at']),
      lastError: _s(json['last_error']),
      createdAt: _t(json['created_at_ms'] ?? json['created_at']),
      updatedAt: _t(json['updated_at_ms'] ?? json['updated_at']),
    );
  }

  Map<String, dynamic> toJson({String? writeOnlyToken}) => {
        if (id.isNotEmpty) 'id': id,
        'name': name,
        'kind': kind,
        'repo_url': repoUrl,
        if (defaultBranch.isNotEmpty) 'default_branch': defaultBranch,
        if (subpath.isNotEmpty) 'subpath': subpath,
        if (secretName.isNotEmpty) 'secret_name': secretName,
        if (authType.isNotEmpty) 'auth_type': authType,
        'allow_private_net': allowPrivateNet,
        if (fetcherMachineId.isNotEmpty) 'fetcher_machine_id': fetcherMachineId,
        'enabled': enabled,
        if (description.isNotEmpty) 'description': description,
        if (writeOnlyToken != null && writeOnlyToken.trim().isNotEmpty)
          'token': writeOnlyToken.trim(),
      };
}

class SkillAssignment {
  const SkillAssignment({
    this.id = '',
    required this.skillId,
    this.machineId = '',
    required this.clientId,
    this.targetKey = '',
    this.scope = kSkillScopeGlobal,
    this.projectId = '',
    required this.enabled,
    this.deployMode = '',
    this.updatedAt,
  });

  final String id;
  final String skillId;
  final String machineId;
  final String clientId;
  final String targetKey;
  final String scope;
  final String projectId;
  final bool enabled;
  final String deployMode;
  final DateTime? updatedAt;

  bool get isWildcardMachine => machineId.isEmpty || machineId == '*';

  factory SkillAssignment.fromJson(Map<String, dynamic> json) {
    return SkillAssignment(
      id: _s(json['id']),
      skillId: _s(json['skill_id']),
      machineId: _s(json['machine_id']),
      clientId: _s(json['client_id']),
      targetKey: _s(json['target_key']),
      scope: _s(json['scope'], kSkillScopeGlobal),
      projectId: _s(json['project_id']),
      enabled: _b(json['enabled']),
      deployMode: _s(json['deploy_mode']),
      updatedAt: _t(json['updated_at_ms'] ?? json['updated_at']),
    );
  }

  Map<String, dynamic> toJson({bool clearMachineOverrides = false}) {
    final normalizedScope = normalizeSkillAssignmentScope(scope);
    return {
      if (id.isNotEmpty) 'id': id,
      'skill_id': skillId,
      if (machineId.isNotEmpty) 'machine_id': machineId,
      'client_id': clientId,
      if (targetKey.isNotEmpty) 'target_key': targetKey,
      'scope': normalizedScope,
      if (normalizedScope == kSkillScopeProject && projectId.isNotEmpty)
        'project_id': projectId,
      'enabled': enabled,
      if (deployMode.isNotEmpty) 'deploy_mode': deployMode,
      if (clearMachineOverrides && isWildcardMachine)
        'clear_machine_overrides': true,
    };
  }

  SkillAssignment copyWith({
    bool? enabled,
    String? deployMode,
    DateTime? updatedAt,
  }) {
    return SkillAssignment(
      id: id,
      skillId: skillId,
      machineId: machineId,
      clientId: clientId,
      targetKey: targetKey,
      scope: scope,
      projectId: projectId,
      enabled: enabled ?? this.enabled,
      deployMode: deployMode ?? this.deployMode,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

class SkillConflict {
  const SkillConflict({
    required this.id,
    this.skillId = '',
    required this.skillSlug,
    this.machineId = '',
    required this.clientId,
    this.targetKey = '',
    required this.targetPath,
    required this.kind,
    this.state = '',
    this.expectedTreeSha256 = '',
    this.deployedTreeSha256 = '',
    this.localTreeSha256 = '',
    this.message = '',
    this.detectedAt,
  });

  final String id;
  final String skillId;
  final String skillSlug;
  final String machineId;
  final String clientId;
  final String targetKey;
  final String targetPath;
  final String kind;
  final String state;
  final String expectedTreeSha256;
  final String deployedTreeSha256;
  final String localTreeSha256;
  final String message;
  final DateTime? detectedAt;

  factory SkillConflict.fromJson(Map<String, dynamic> json) {
    return SkillConflict(
      id: _s(json['id']),
      skillId: _s(json['skill_id']),
      skillSlug: _s(json['skill_slug']),
      machineId: _s(json['machine_id']),
      clientId: _s(json['client_id']),
      targetKey: _s(json['target_key']),
      targetPath: _s(json['target_path']),
      kind: _s(json['kind']),
      state: _s(json['state']),
      expectedTreeSha256: _s(json['expected_tree_sha256']),
      deployedTreeSha256: _s(json['deployed_tree_sha256']),
      localTreeSha256: _s(json['local_tree_sha256']),
      message: _s(json['message']),
      detectedAt: _t(json['detected_at_ms'] ?? json['detected_at']),
    );
  }
}

class SkillDeployedItem {
  const SkillDeployedItem({
    this.skillId = '',
    required this.slug,
    this.name = '',
    required this.path,
    required this.state,
    this.deployMode = '',
    this.treeSha256 = '',
    this.readOnly = false,
    this.updatedAt,
  });

  final String skillId;
  final String slug;
  final String name;
  final String path;
  final String state;
  final String deployMode;
  final String treeSha256;
  final bool readOnly;
  final DateTime? updatedAt;

  factory SkillDeployedItem.fromJson(Map<String, dynamic> json) {
    return SkillDeployedItem(
      skillId: _s(json['skill_id']),
      slug: _s(json['slug']),
      name: _s(json['name']),
      path: _s(json['path']),
      state: _s(json['state']),
      deployMode: _s(json['deploy_mode']),
      treeSha256: _s(json['tree_sha256']),
      readOnly: _b(json['read_only']),
      updatedAt: _t(json['updated_at_ms'] ?? json['updated_at']),
    );
  }
}

class SkillClientStatus {
  const SkillClientStatus({
    required this.clientId,
    this.displayName = '',
    this.targetKey = '',
    this.environment = kSkillClientEnvNative,
    this.accountLabel = '',
    this.installed = true,
    this.managed = false,
    this.universal = false,
    this.crossBoundary = false,
    this.skillsDir = '',
    this.canonicalDir = '',
    this.sharedWithClients = const [],
    this.defaultDeployMode = kSkillDeployModeAuto,
    this.effectiveDeployMode = kSkillDeployModeAuto,
    this.managedCount = 0,
    this.unmanagedCount = 0,
    this.conflictCount = 0,
    this.reloadHint = '',
    this.notes = '',
    this.projectId = '',
    this.deployedSkills = const [],
  });

  final String clientId;
  final String displayName;
  final String targetKey;
  final String environment;
  final String accountLabel;
  final bool installed;
  final bool managed;
  final bool universal;
  final bool crossBoundary;
  final String skillsDir;
  final String canonicalDir;
  final List<String> sharedWithClients;
  final String defaultDeployMode;
  final String effectiveDeployMode;
  final int managedCount;
  final int unmanagedCount;
  final int conflictCount;
  final String reloadHint;
  final String notes;
  final String projectId;
  final List<SkillDeployedItem> deployedSkills;

  String get title => skillClientDisplayName(clientId, fallback: displayName);

  factory SkillClientStatus.fromJson(Map<String, dynamic> json) {
    final rawDeployed = json['deployed_skills'];
    return SkillClientStatus(
      clientId: _s(json['client_id']),
      displayName: _s(json['display_name']),
      targetKey: _s(json['target_key']),
      environment: _s(json['environment'], kSkillClientEnvNative),
      accountLabel: _s(json['account_label']),
      installed: _b(json['installed']),
      managed: _b(json['managed']),
      universal: _b(json['universal']),
      crossBoundary: _b(json['cross_boundary']),
      skillsDir: _s(json['skills_dir']),
      canonicalDir: _s(json['canonical_dir']),
      sharedWithClients: _sList(json['shared_with_clients']),
      defaultDeployMode: _s(json['default_deploy_mode'], kSkillDeployModeAuto),
      effectiveDeployMode:
          _s(json['effective_deploy_mode'], kSkillDeployModeAuto),
      managedCount: _i(json['managed_count']),
      unmanagedCount: _i(json['unmanaged_count']),
      conflictCount: _i(json['conflict_count']),
      reloadHint: _s(json['reload_hint']),
      notes: _s(json['notes']),
      projectId: _s(json['project_id']),
      deployedSkills: rawDeployed is List
          ? [
              for (final item in rawDeployed)
                if (item is Map)
                  SkillDeployedItem.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
    );
  }
}

class SkillMachineStatus {
  const SkillMachineStatus({
    required this.machineId,
    this.machineName = '',
    this.platform = '',
    this.online = false,
    this.syncState = kSkillSyncStateSynced,
    this.configVersion = 0,
    this.configHash = '',
    this.centralStoreDir = '',
    this.managedSkillCount = 0,
    this.deployedCount = 0,
    this.unmanagedCount = 0,
    this.conflictCount = 0,
    this.snapshotCount = 0,
    this.pendingBundles = const [],
    this.clients = const [],
    this.universalDir,
    this.conflicts = const [],
    this.lastError = '',
    this.lastSyncedAt,
    this.updatedAt,
  });

  final String machineId;
  final String machineName;
  final String platform;
  final bool online;
  final String syncState;
  final int configVersion;
  final String configHash;
  final String centralStoreDir;
  final int managedSkillCount;
  final int deployedCount;
  final int unmanagedCount;
  final int conflictCount;
  final int snapshotCount;
  final List<String> pendingBundles;
  final List<SkillClientStatus> clients;
  final SkillClientStatus? universalDir;
  final List<SkillConflict> conflicts;
  final String lastError;
  final DateTime? lastSyncedAt;
  final DateTime? updatedAt;

  String get displayName =>
      machineName.trim().isNotEmpty ? machineName.trim() : machineId;

  bool get hasConflicts => conflictCount > 0 || conflicts.isNotEmpty;
  bool get isPending =>
      syncState == kSkillSyncStatePending || pendingBundles.isNotEmpty;

  factory SkillMachineStatus.fromJson(Map<String, dynamic> json) {
    final rawClients = json['clients'];
    final rawUniversal = json['universal_dir'];
    final rawConflicts = json['conflicts'];
    return SkillMachineStatus(
      machineId: _s(json['machine_id']),
      machineName: _s(json['machine_name'], _s(json['machine_id'])),
      platform: _s(json['platform']),
      online: _b(json['online']),
      syncState: _s(json['sync_state'], kSkillSyncStateSynced),
      configVersion: _i(json['config_version']),
      configHash: _s(json['config_hash']),
      centralStoreDir: _s(json['central_store_dir']),
      managedSkillCount: _i(json['managed_skill_count']),
      deployedCount: _i(json['deployed_count']),
      unmanagedCount: _i(json['unmanaged_count']),
      conflictCount: _i(json['conflict_count']),
      snapshotCount: _i(json['snapshot_count']),
      pendingBundles: _sList(json['pending_bundles']),
      clients: rawClients is List
          ? [
              for (final item in rawClients)
                if (item is Map)
                  SkillClientStatus.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
      universalDir: rawUniversal is Map
          ? SkillClientStatus.fromJson(rawUniversal.cast<String, dynamic>())
          : null,
      conflicts: rawConflicts is List
          ? [
              for (final item in rawConflicts)
                if (item is Map)
                  SkillConflict.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
      lastError: _s(json['last_error']),
      lastSyncedAt: _t(json['last_synced_at_ms'] ?? json['last_synced_at']),
      updatedAt: _t(json['updated_at_ms'] ?? json['updated_at']),
    );
  }

  SkillMachineStatus copyWith({
    String? machineName,
    String? platform,
    bool? online,
    String? syncState,
    int? configVersion,
    int? managedSkillCount,
    int? deployedCount,
    int? unmanagedCount,
    int? conflictCount,
    int? snapshotCount,
    List<SkillClientStatus>? clients,
    SkillClientStatus? universalDir,
    List<SkillConflict>? conflicts,
    String? lastError,
    DateTime? lastSyncedAt,
    DateTime? updatedAt,
  }) {
    return SkillMachineStatus(
      machineId: machineId,
      machineName: machineName ?? this.machineName,
      platform: platform ?? this.platform,
      online: online ?? this.online,
      syncState: syncState ?? this.syncState,
      configVersion: configVersion ?? this.configVersion,
      configHash: configHash,
      centralStoreDir: centralStoreDir,
      managedSkillCount: managedSkillCount ?? this.managedSkillCount,
      deployedCount: deployedCount ?? this.deployedCount,
      unmanagedCount: unmanagedCount ?? this.unmanagedCount,
      conflictCount: conflictCount ?? this.conflictCount,
      snapshotCount: snapshotCount ?? this.snapshotCount,
      pendingBundles: pendingBundles,
      clients: clients ?? this.clients,
      universalDir: universalDir ?? this.universalDir,
      conflicts: conflicts ?? this.conflicts,
      lastError: lastError ?? this.lastError,
      lastSyncedAt: lastSyncedAt ?? this.lastSyncedAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

class SkillSearchResult {
  const SkillSearchResult({
    required this.id,
    required this.name,
    this.slug = '',
    this.description = '',
    required this.market,
    this.author = '',
    this.repo = '',
    this.subpath = '',
    required this.installSpec,
    this.homepageUrl = '',
    this.stars = 0,
    this.installs = 0,
    this.tags = const [],
    this.updatedAt,
  });

  final String id;
  final String name;
  final String slug;
  final String description;
  final String market;
  final String author;
  final String repo;
  final String subpath;
  final String installSpec;
  final String homepageUrl;
  final int stars;
  final int installs;
  final List<String> tags;
  final DateTime? updatedAt;

  factory SkillSearchResult.fromJson(Map<String, dynamic> json) {
    return SkillSearchResult(
      id: _s(json['id']),
      name: _s(json['name'], _s(json['slug'])),
      slug: _s(json['slug']),
      description: _s(json['description']),
      market: _s(json['market']),
      author: _s(json['author']),
      repo: _s(json['repo']),
      subpath: _s(json['subpath']),
      installSpec: _s(json['install_spec']),
      homepageUrl: _s(json['homepage_url']),
      stars: _i(json['stars']),
      installs: _i(json['installs']),
      tags: _sList(json['tags']),
      updatedAt: _t(json['updated_at_ms'] ?? json['updated_at']),
    );
  }
}

class SkillSearchResponse {
  const SkillSearchResponse({
    this.query = '',
    this.enabled = true,
    this.items = const [],
    this.warnings = const [],
    this.fetchedLocally = false,
  });

  final String query;
  final bool enabled;
  final List<SkillSearchResult> items;
  final List<String> warnings;

  /// 标记本次搜索结果是否由桌面端经本机网络/代理直接拉取（纯客户端运行态标记）。
  final bool fetchedLocally;

  factory SkillSearchResponse.fromJson(Map<String, dynamic> json) {
    final rawItems = json['items'];
    return SkillSearchResponse(
      query: _s(json['query']),
      enabled: _b(json['enabled'], true),
      items: rawItems is List
          ? [
              for (final item in rawItems)
                if (item is Map)
                  SkillSearchResult.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
      warnings: _sList(json['warnings']),
    );
  }
}

class SkillConfigSnapshot {
  const SkillConfigSnapshot({
    this.version = 0,
    this.settings = const SkillSettings(),
    this.skills = const [],
    this.assignments = const [],
    this.sources = const [],
    this.machines = const [],
    this.updatedAt,
  });

  final int version;
  final SkillSettings settings;
  final List<SkillRecord> skills;
  final List<SkillAssignment> assignments;
  final List<SkillSource> sources;
  final List<SkillMachineStatus> machines;
  final DateTime? updatedAt;

  factory SkillConfigSnapshot.fromJson(Map<String, dynamic> json) {
    final rawSettings = json['settings'];
    final rawSkills = json['skills'];
    final rawAssign = json['assignments'];
    final rawSources = json['sources'];
    final rawMachines = json['machines'];
    return SkillConfigSnapshot(
      version: _i(json['version']),
      settings: rawSettings is Map
          ? SkillSettings.fromJson(rawSettings.cast<String, dynamic>())
          : const SkillSettings(),
      skills: rawSkills is List
          ? [
              for (final item in rawSkills)
                if (item is Map)
                  SkillRecord.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
      assignments: rawAssign is List
          ? [
              for (final item in rawAssign)
                if (item is Map)
                  SkillAssignment.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
      sources: rawSources is List
          ? [
              for (final item in rawSources)
                if (item is Map)
                  SkillSource.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
      machines: rawMachines is List
          ? [
              for (final item in rawMachines)
                if (item is Map)
                  SkillMachineStatus.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
      updatedAt: _t(json['updated_at_ms'] ?? json['updated_at']),
    );
  }

  SkillConfigSnapshot copyWith({
    int? version,
    SkillSettings? settings,
    List<SkillRecord>? skills,
    List<SkillAssignment>? assignments,
    List<SkillSource>? sources,
    List<SkillMachineStatus>? machines,
    DateTime? updatedAt,
  }) {
    return SkillConfigSnapshot(
      version: version ?? this.version,
      settings: settings ?? this.settings,
      skills: skills ?? this.skills,
      assignments: assignments ?? this.assignments,
      sources: sources ?? this.sources,
      machines: machines ?? this.machines,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

class SkillMachinesOverviewResponse {
  const SkillMachinesOverviewResponse({
    this.configVersion = 0,
    this.machines = const [],
  });

  final int configVersion;
  final List<SkillMachineStatus> machines;

  factory SkillMachinesOverviewResponse.fromJson(Map<String, dynamic> json) {
    final rawMachines = json['machines'];
    return SkillMachinesOverviewResponse(
      configVersion: _i(json['config_version']),
      machines: rawMachines is List
          ? [
              for (final item in rawMachines)
                if (item is Map)
                  SkillMachineStatus.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
    );
  }
}

class SkillBundleUploadResponse {
  const SkillBundleUploadResponse({
    this.ok = false,
    this.bundle = const SkillBundleMeta(),
    this.reused = false,
    this.audit = const SkillAuditSummary(),
    this.suggestedSlug = '',
    this.name = '',
    this.description = '',
    this.license = '',
    this.compatibility = '',
    this.allowedTools = const [],
    this.metadata = const {},
    this.extensions = const {},
    this.markdownBody = '',
    this.truncated = false,
    this.warnings = const [],
  });

  final bool ok;
  final SkillBundleMeta bundle;
  final bool reused;
  final SkillAuditSummary audit;
  final String suggestedSlug;
  final String name;
  final String description;
  final String license;
  final String compatibility;
  final List<String> allowedTools;
  final Map<String, String> metadata;
  final Map<String, dynamic> extensions;
  final String markdownBody;
  final bool truncated;
  final List<String> warnings;

  SkillFetchPreviewResponse toPreviewResponse({
    String rawInput = '',
    SkillOrigin? originOverride,
    String fallbackSlugHint = '',
  }) {
    final cleanHint = fallbackSlugHint
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9_-]+'), '-')
        .replaceAll(RegExp(r'^[-_]+|[-_]+$'), '');
    final effectiveSlug = (suggestedSlug.isEmpty ||
            (suggestedSlug == 'skill' && cleanHint.isNotEmpty))
        ? (cleanHint.isNotEmpty ? cleanHint : suggestedSlug)
        : suggestedSlug;
    return SkillFetchPreviewResponse(
      ok: ok,
      suggestedSlug: effectiveSlug,
      name: name.isNotEmpty ? name : effectiveSlug,
      description: description,
      license: license,
      compatibility: compatibility,
      allowedTools: allowedTools,
      metadata: metadata,
      extensions: extensions,
      markdownBody: markdownBody,
      truncated: truncated,
      origin: originOverride ??
          SkillOrigin(
            kind: kSkillSourceKindArchive,
            rawInput: rawInput,
          ),
      bundle: bundle,
      audit: audit,
      warnings: warnings,
    );
  }

  factory SkillBundleUploadResponse.fromJson(Map<String, dynamic> json) {
    final rawBundle = json['bundle'];
    final rawAudit = json['audit'];
    final rawExt = json['extensions'];
    return SkillBundleUploadResponse(
      ok: _b(json['ok'], true),
      bundle: rawBundle is Map
          ? SkillBundleMeta.fromJson(rawBundle.cast<String, dynamic>())
          : const SkillBundleMeta(),
      reused: _b(json['reused']),
      audit: rawAudit is Map
          ? SkillAuditSummary.fromJson(rawAudit.cast<String, dynamic>())
          : const SkillAuditSummary(),
      suggestedSlug: _s(json['suggested_slug']),
      name: _s(json['name']),
      description: _s(json['description']),
      license: _s(json['license']),
      compatibility: _s(json['compatibility']),
      allowedTools: _sList(json['allowed_tools']),
      metadata: _sMap(json['metadata']),
      extensions:
          rawExt is Map ? rawExt.cast<String, dynamic>() : const {},
      markdownBody: _s(json['markdown_body']),
      truncated: _b(json['truncated']),
      warnings: _sList(json['warnings']),
    );
  }
}

class SkillMutationResponse {
  const SkillMutationResponse({
    this.ok = false,
    this.version = 0,
    this.settings,
    this.skill,
    this.assignment,
    this.source,
    this.overridesCleared = false,
  });

  final bool ok;
  final int version;
  final SkillSettings? settings;
  final SkillRecord? skill;
  final SkillAssignment? assignment;
  final SkillSource? source;
  final bool overridesCleared;

  factory SkillMutationResponse.fromJson(Map<String, dynamic> json) {
    final rawSettings = json['settings'];
    final rawSkill = json['skill'];
    final rawAssign = json['assignment'];
    final rawSource = json['source'];
    return SkillMutationResponse(
      ok: _b(json['ok']),
      version: _i(json['version']),
      settings: rawSettings is Map
          ? SkillSettings.fromJson(rawSettings.cast<String, dynamic>())
          : null,
      skill: rawSkill is Map
          ? SkillRecord.fromJson(rawSkill.cast<String, dynamic>())
          : null,
      assignment: rawAssign is Map
          ? SkillAssignment.fromJson(rawAssign.cast<String, dynamic>())
          : null,
      source: rawSource is Map
          ? SkillSource.fromJson(rawSource.cast<String, dynamic>())
          : null,
      overridesCleared: _b(json['overrides_cleared']),
    );
  }
}

class SkillFetchRequest {
  const SkillFetchRequest({
    required this.sourceInput,
    this.sourceId = '',
    this.ref = '',
    this.subpath = '',
    this.fetcherMachineId = '',
    this.preferLocalFetch = true,
    this.marketName = '',
    this.marketSlug = '',
  });

  final String sourceInput;
  final String sourceId;
  final String ref;
  final String subpath;
  final String fetcherMachineId;

  /// 客户端本机优先拉取开关（不序列化到服务端请求，公网公开源在桌面端默认优先本机拉取并上传归档）。
  final bool preferLocalFetch;
  final String marketName;
  final String marketSlug;

  Map<String, dynamic> toJson() => {
        'source_input': sourceInput,
        if (sourceId.isNotEmpty) 'source_id': sourceId,
        if (ref.isNotEmpty) 'git_ref': ref,
        if (subpath.isNotEmpty) 'subpath': subpath,
        if (fetcherMachineId.isNotEmpty) 'fetcher_machine_id': fetcherMachineId,
      };
}

class SkillFetchPreviewResponse {
  const SkillFetchPreviewResponse({
    this.ok = false,
    this.suggestedSlug = '',
    this.name = '',
    this.description = '',
    this.license = '',
    this.compatibility = '',
    this.allowedTools = const [],
    this.metadata = const {},
    this.extensions = const {},
    this.markdownBody = '',
    this.truncated = false,
    this.origin = const SkillOrigin(),
    this.bundle = const SkillBundleMeta(),
    this.audit = const SkillAuditSummary(),
    this.warnings = const [],
    this.availablePaths = const [],
    this.error = '',
  });

  final bool ok;
  final String suggestedSlug;
  final String name;
  final String description;
  final String license;
  final String compatibility;
  final List<String> allowedTools;
  final Map<String, String> metadata;
  final Map<String, dynamic> extensions;
  final String markdownBody;
  final bool truncated;
  final SkillOrigin origin;
  final SkillBundleMeta bundle;
  final SkillAuditSummary audit;
  final List<String> warnings;
  final List<String> availablePaths;
  final String error;

  factory SkillFetchPreviewResponse.fromJson(Map<String, dynamic> json) {
    final rawOrigin = json['origin'];
    final rawBundle = json['bundle'];
    final rawAudit = json['audit'];
    final rawExt = json['extensions'];
    return SkillFetchPreviewResponse(
      ok: _b(json['ok'], true),
      suggestedSlug: _s(json['suggested_slug']),
      name: _s(json['name'], _s(json['suggested_slug'])),
      description: _s(json['description']),
      license: _s(json['license']),
      compatibility: _s(json['compatibility']),
      allowedTools: _sList(json['allowed_tools']),
      metadata: _sMap(json['metadata']),
      extensions:
          rawExt is Map ? rawExt.cast<String, dynamic>() : const {},
      markdownBody: _s(json['markdown_body']),
      truncated: _b(json['truncated']),
      origin: rawOrigin is Map
          ? SkillOrigin.fromJson(rawOrigin.cast<String, dynamic>())
          : const SkillOrigin(),
      bundle: rawBundle is Map
          ? SkillBundleMeta.fromJson(rawBundle.cast<String, dynamic>())
          : const SkillBundleMeta(),
      audit: rawAudit is Map
          ? SkillAuditSummary.fromJson(rawAudit.cast<String, dynamic>())
          : const SkillAuditSummary(),
      warnings: _sList(json['warnings']),
      availablePaths: _sList(json['available_paths']),
      error: _err(json['error']),
    );
  }
}

class SkillInstallRequest {
  const SkillInstallRequest({
    required this.slug,
    this.name = '',
    this.description = '',
    this.scope = kSkillScopeGlobal,
    this.machineId = '',
    this.projectId = '',
    this.tags = const [],
    this.deployMode = '',
    required this.bundleSha256,
    this.treeSha256 = '',
    this.origin = const SkillOrigin(),
    this.audit = const SkillAuditSummary(),
    this.allowHighRisk = false,
    this.assignments = const [],
    this.overwrite = false,
  });

  final String slug;
  final String name;
  final String description;
  final String scope;
  final String machineId;
  final String projectId;
  final List<String> tags;
  final String deployMode;
  final String bundleSha256;
  final String treeSha256;
  final SkillOrigin origin;
  final SkillAuditSummary audit;
  final bool allowHighRisk;
  final List<SkillAssignment> assignments;
  final bool overwrite;

  Map<String, dynamic> toJson() => {
        'slug': slug,
        if (name.isNotEmpty) 'name': name,
        if (description.isNotEmpty) 'description': description,
        'scope': scope,
        if (machineId.isNotEmpty) 'machine_id': machineId,
        if (projectId.isNotEmpty) 'project_id': projectId,
        if (tags.isNotEmpty) 'tags': tags,
        if (deployMode.isNotEmpty) 'deploy_mode': deployMode,
        'bundle_sha256': bundleSha256,
        if (treeSha256.isNotEmpty) 'tree_sha256': treeSha256,
        'origin': origin.toJson(),
        'audit': audit.toJson(),
        if (allowHighRisk) 'allow_high_risk': true,
        if (allowHighRisk) 'confirm_high_risk': true,
        if (assignments.isNotEmpty)
          'assignments': [for (final a in assignments) a.toJson()],
        if (overwrite) 'overwrite': true,
      };
}

// ---- 远程命令载荷与结果模型 ----

class SkillImportSelection {
  const SkillImportSelection({
    required this.candidateId,
    required this.slug,
    required this.sourcePath,
    this.relinkPaths = const [],
    this.scope = kSkillScopeGlobal,
    this.projectId = '',
    this.targetClients = const [],
    this.tags = const [],
    this.overwrite = false,
    this.conflictPolicy = kSkillImportConflictPolicySkip,
    this.allowHighRisk = false,
    this.relinkSources = true,
  });

  final String candidateId;
  final String slug;
  final String sourcePath;
  final List<String> relinkPaths;
  final String scope;
  final String projectId;
  final List<String> targetClients;
  final List<String> tags;
  final bool overwrite;
  final String conflictPolicy;
  final bool allowHighRisk;
  final bool relinkSources;

  Map<String, dynamic> toJson() => {
        'candidate_id': candidateId,
        'slug': slug,
        'source_path': sourcePath,
        if (relinkPaths.isNotEmpty) 'relink_paths': relinkPaths,
        'scope': scope,
        if (projectId.isNotEmpty) 'project_id': projectId,
        if (targetClients.isNotEmpty) 'target_clients': targetClients,
        if (tags.isNotEmpty) 'tags': tags,
        if (overwrite) 'overwrite': overwrite,
        if (conflictPolicy.isNotEmpty) 'conflict_policy': conflictPolicy,
        if (allowHighRisk) 'allow_high_risk': allowHighRisk,
        'relink_sources': relinkSources,
      };
}

class SkillCommandPayload {
  const SkillCommandPayload({
    this.skillId = '',
    this.skillSlug = '',
    this.clientId = '',
    this.targetKey = '',
    this.targetPath = '',
    this.scope = '',
    this.projectId = '',
    this.includeProjectSkills = true,
    this.includeWsl = true,
    this.includeOrca = true,
    this.includeUnmanaged = false,
    this.skipCandidates = false,
    this.force = false,
    this.apply = false,
    this.targetVersion = 0,
    this.imports = const [],
    this.sourceInput = '',
    this.sourceId = '',
    this.ref = '',
    this.subpath = '',
    this.uploadBundle = true,
    this.allowHighRisk = false,
    this.relativePath = '',
    this.maxBytes = kSkillReadFileMaxBytes,
    this.conflictId = '',
    this.conflictAction = '',
    this.skillIds = const [],
    this.snapshotId = '',
    this.expectedTreeSha256 = '',
  });

  final String skillId;
  final String skillSlug;
  final String clientId;
  final String targetKey;
  final String targetPath;
  final String scope;
  final String projectId;
  final bool includeProjectSkills;
  final bool includeWsl;
  final bool includeOrca;
  final bool includeUnmanaged;
  final bool skipCandidates;
  final bool force;
  final bool apply;
  final int targetVersion;
  final List<SkillImportSelection> imports;
  final String sourceInput;
  final String sourceId;
  final String ref;
  final String subpath;
  final bool uploadBundle;
  final bool allowHighRisk;
  final String relativePath;
  final int maxBytes;
  final String conflictId;
  final String conflictAction;
  final List<String> skillIds;
  final String snapshotId;
  final String expectedTreeSha256;

  Map<String, dynamic> toJson() => {
        if (skillId.isNotEmpty) 'skill_id': skillId,
        if (skillSlug.isNotEmpty) 'skill_slug': skillSlug,
        if (clientId.isNotEmpty) 'client_id': clientId,
        if (targetKey.isNotEmpty) 'target_key': targetKey,
        if (targetPath.isNotEmpty) 'target_path': targetPath,
        if (scope.isNotEmpty) 'scope': scope,
        if (projectId.isNotEmpty) 'project_id': projectId,
        if (includeProjectSkills) 'include_project_skills': true,
        if (includeWsl) 'include_wsl': true,
        if (includeOrca) 'include_orca': true,
        if (includeUnmanaged) 'include_unmanaged': true,
        if (skipCandidates) 'skip_candidates': true,
        if (force) 'force': true,
        if (apply) 'apply': true,
        if (targetVersion > 0) 'target_version': targetVersion,
        if (imports.isNotEmpty)
          'imports': [for (final item in imports) item.toJson()],
        if (sourceInput.isNotEmpty) 'source_input': sourceInput,
        if (sourceId.isNotEmpty) 'source_id': sourceId,
        if (ref.isNotEmpty) 'git_ref': ref,
        if (subpath.isNotEmpty) 'subpath': subpath,
        if (uploadBundle) 'upload_bundle': true,
        if (allowHighRisk) 'allow_high_risk': true,
        if (relativePath.isNotEmpty) 'relative_path': relativePath,
        if (maxBytes > 0) 'max_bytes': maxBytes,
        if (conflictId.isNotEmpty) 'conflict_id': conflictId,
        if (conflictAction.isNotEmpty) 'conflict_action': conflictAction,
        if (skillIds.isNotEmpty) 'skill_ids': skillIds,
        if (snapshotId.isNotEmpty) 'snapshot_id': snapshotId,
        if (expectedTreeSha256.isNotEmpty)
          'expected_tree_sha256': expectedTreeSha256,
      };

  /// 包装为 `CommandPayload.Skill` 对应的顶层 JSON。
  Map<String, dynamic> toCommandPayload() => {'skill': toJson()};
}

class SkillScanCandidate {
  const SkillScanCandidate({
    required this.id,
    required this.slug,
    this.name = '',
    this.description = '',
    required this.clientId,
    this.targetKey = '',
    this.environment = kSkillClientEnvNative,
    required this.sourcePath,
    this.canonicalPath = '',
    this.state = kSkillTargetStateUnmanagedExternal,
    this.treeSha256 = '',
    this.fileCount = 0,
    this.totalBytes = 0,
    this.readOnly = false,
    this.projectId = '',
    this.alreadyInHub = false,
    this.audit = const SkillAuditSummary(),
    this.warnings = const [],
  });

  final String id;
  final String slug;
  final String name;
  final String description;
  final String clientId;
  final String targetKey;
  final String environment;
  final String sourcePath;
  final String canonicalPath;
  final String state;
  final String treeSha256;
  final int fileCount;
  final int totalBytes;
  final bool readOnly;
  final String projectId;
  final bool alreadyInHub;
  final SkillAuditSummary audit;
  final List<String> warnings;

  String get displayName => name.trim().isNotEmpty ? name.trim() : slug;

  factory SkillScanCandidate.fromJson(Map<String, dynamic> json) {
    final rawAudit = json['audit'];
    return SkillScanCandidate(
      id: _s(json['id']),
      slug: _s(json['slug']),
      name: _s(json['name']),
      description: _s(json['description']),
      clientId: _s(json['client_id']),
      targetKey: _s(json['target_key']),
      environment: _s(json['environment'], kSkillClientEnvNative),
      sourcePath: _s(json['source_path']),
      canonicalPath: _s(json['canonical_path']),
      state: _s(json['state'], kSkillTargetStateUnmanagedExternal),
      treeSha256: _s(json['tree_sha256']),
      fileCount: _i(json['file_count']),
      totalBytes: _i(json['total_bytes']),
      readOnly: _b(json['read_only']),
      projectId: _s(json['project_id']),
      alreadyInHub: _b(json['already_in_hub']),
      audit: rawAudit is Map
          ? SkillAuditSummary.fromJson(rawAudit.cast<String, dynamic>())
          : const SkillAuditSummary(),
      warnings: _sList(json['warnings']),
    );
  }
}

class SkillScanDuplicateGroup {
  const SkillScanDuplicateGroup({
    required this.slug,
    this.identicalContent = true,
    this.distinctHashCount = 1,
    this.candidates = const [],
  });

  final String slug;
  final bool identicalContent;
  final int distinctHashCount;
  final List<SkillScanCandidate> candidates;

  factory SkillScanDuplicateGroup.fromJson(Map<String, dynamic> json) {
    final rawCands = json['candidates'];
    return SkillScanDuplicateGroup(
      slug: _s(json['slug']),
      identicalContent: _b(json['identical_content'], true),
      distinctHashCount: _i(json['distinct_hash_count'], 1),
      candidates: rawCands is List
          ? [
              for (final item in rawCands)
                if (item is Map)
                  SkillScanCandidate.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
    );
  }
}

class SkillScanResult {
  const SkillScanResult({
    required this.machineId,
    this.centralStoreDir = '',
    this.clients = const [],
    this.universalDir,
    this.candidates = const [],
    this.duplicateGroups = const [],
    this.conflicts = const [],
    this.scannedAt,
  });

  final String machineId;
  final String centralStoreDir;
  final List<SkillClientStatus> clients;
  final SkillClientStatus? universalDir;
  final List<SkillScanCandidate> candidates;
  final List<SkillScanDuplicateGroup> duplicateGroups;
  final List<SkillConflict> conflicts;
  final DateTime? scannedAt;

  factory SkillScanResult.fromJson(Map<String, dynamic> json) {
    final rawClients = json['clients'];
    final rawUniversal = json['universal_dir'];
    final rawCands = json['candidates'];
    final rawGroups = json['duplicate_groups'];
    final rawConflicts = json['conflicts'];
    return SkillScanResult(
      machineId: _s(json['machine_id']),
      centralStoreDir: _s(json['central_store_dir']),
      clients: rawClients is List
          ? [
              for (final item in rawClients)
                if (item is Map)
                  SkillClientStatus.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
      universalDir: rawUniversal is Map
          ? SkillClientStatus.fromJson(rawUniversal.cast<String, dynamic>())
          : null,
      candidates: rawCands is List
          ? [
              for (final item in rawCands)
                if (item is Map)
                  SkillScanCandidate.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
      duplicateGroups: rawGroups is List
          ? [
              for (final item in rawGroups)
                if (item is Map)
                  SkillScanDuplicateGroup.fromJson(
                    item.cast<String, dynamic>(),
                  ),
            ]
          : const [],
      conflicts: rawConflicts is List
          ? [
              for (final item in rawConflicts)
                if (item is Map)
                  SkillConflict.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
      scannedAt: _t(json['scanned_at_ms'] ?? json['scanned_at']),
    );
  }
}

class SkillImportItemResult {
  const SkillImportItemResult({
    this.candidateId = '',
    required this.slug,
    this.skillId = '',
    this.scope = '',
    required this.status,
    this.relinked = 0,
    this.reason = '',
    this.warnings = const [],
  });

  final String candidateId;
  final String slug;
  final String skillId;
  final String scope;
  final String status;
  final int relinked;
  final String reason;
  final List<String> warnings;

  bool get isSuccess =>
      status == kSkillImportItemStatusCreated ||
      status == kSkillImportItemStatusUpdated;

  factory SkillImportItemResult.fromJson(Map<String, dynamic> json) {
    return SkillImportItemResult(
      candidateId: _s(json['candidate_id']),
      slug: _s(json['slug']),
      skillId: _s(json['skill_id']),
      scope: _s(json['scope']),
      status: _s(json['status']),
      relinked: _i(json['relinked']),
      reason: _s(json['reason']),
      warnings: _sList(json['warnings']),
    );
  }
}

class SkillImportCommitResult {
  const SkillImportCommitResult({
    this.ok = false,
    this.imported = 0,
    this.created = 0,
    this.updated = 0,
    this.skipped = 0,
    this.conflict = 0,
    this.failed = 0,
    this.relinked = 0,
    this.uploadedBundles = 0,
    this.configVersion = 0,
    this.importedIds = const [],
    this.items = const [],
    this.warnings = const [],
    this.error = '',
  });

  final bool ok;
  final int imported;
  final int created;
  final int updated;
  final int skipped;
  final int conflict;
  final int failed;
  final int relinked;
  final int uploadedBundles;
  final int configVersion;
  final List<String> importedIds;
  final List<SkillImportItemResult> items;
  final List<String> warnings;
  final String error;

  factory SkillImportCommitResult.fromJson(Map<String, dynamic> json) {
    final rawItems = json['items'];
    return SkillImportCommitResult(
      ok: _b(json['ok'], true),
      imported: _i(json['imported']),
      created: _i(json['created']),
      updated: _i(json['updated']),
      skipped: _i(json['skipped']),
      conflict: _i(json['conflict']),
      failed: _i(json['failed']),
      relinked: _i(json['relinked']),
      uploadedBundles: _i(json['uploaded_bundles']),
      configVersion: _i(json['config_version']),
      importedIds: _sList(json['imported_ids']),
      items: rawItems is List
          ? [
              for (final item in rawItems)
                if (item is Map)
                  SkillImportItemResult.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
      warnings: _sList(json['warnings']),
      error: _err(json['error']),
    );
  }
}

class SkillApplyAction {
  const SkillApplyAction({
    this.skillId = '',
    required this.skillSlug,
    required this.clientId,
    this.targetKey = '',
    required this.targetPath,
    required this.action,
    this.deployMode = '',
    this.previousState = '',
    this.resultState = '',
    this.sharedRefCount = 0,
    this.snapshotId = '',
    this.reason = '',
  });

  final String skillId;
  final String skillSlug;
  final String clientId;
  final String targetKey;
  final String targetPath;
  final String action;
  final String deployMode;
  final String previousState;
  final String resultState;
  final int sharedRefCount;
  final String snapshotId;
  final String reason;

  factory SkillApplyAction.fromJson(Map<String, dynamic> json) {
    return SkillApplyAction(
      skillId: _s(json['skill_id']),
      skillSlug: _s(json['skill_slug']),
      clientId: _s(json['client_id']),
      targetKey: _s(json['target_key']),
      targetPath: _s(json['target_path']),
      action: _s(json['action']),
      deployMode: _s(json['deploy_mode']),
      previousState: _s(json['previous_state']),
      resultState: _s(json['result_state']),
      sharedRefCount: _i(json['shared_ref_count']),
      snapshotId: _s(json['snapshot_id']),
      reason: _s(json['reason']),
    );
  }
}

class SkillPreviewApplyResult {
  const SkillPreviewApplyResult({
    this.ok = false,
    this.dryRun = true,
    this.configVersion = 0,
    this.actions = const [],
    this.conflicts = const [],
    this.appliedCount = 0,
    this.conflictCount = 0,
    this.skippedCount = 0,
    this.error = '',
  });

  final bool ok;
  final bool dryRun;
  final int configVersion;
  final List<SkillApplyAction> actions;
  final List<SkillConflict> conflicts;
  final int appliedCount;
  final int conflictCount;
  final int skippedCount;
  final String error;

  factory SkillPreviewApplyResult.fromJson(Map<String, dynamic> json) {
    final rawActions = json['actions'];
    final rawConflicts = json['conflicts'];
    return SkillPreviewApplyResult(
      ok: _b(json['ok'], true),
      dryRun: _b(json['dry_run']),
      configVersion: _i(json['config_version']),
      actions: rawActions is List
          ? [
              for (final item in rawActions)
                if (item is Map)
                  SkillApplyAction.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
      conflicts: rawConflicts is List
          ? [
              for (final item in rawConflicts)
                if (item is Map)
                  SkillConflict.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
      appliedCount: _i(json['applied_count']),
      conflictCount: _i(json['conflict_count']),
      skippedCount: _i(json['skipped_count']),
      error: _err(json['error']),
    );
  }
}

class SkillFetchSourceResult {
  const SkillFetchSourceResult({
    this.ok = false,
    this.machineId = '',
    this.uploadedBundle = false,
    this.preview = const SkillFetchPreviewResponse(),
    this.error = '',
  });

  final bool ok;
  final String machineId;
  final bool uploadedBundle;
  final SkillFetchPreviewResponse preview;
  final String error;

  factory SkillFetchSourceResult.fromJson(Map<String, dynamic> json) {
    final rawPreview = json['preview'];
    return SkillFetchSourceResult(
      ok: _b(json['ok'], true),
      machineId: _s(json['machine_id']),
      uploadedBundle: _b(json['uploaded_bundle']),
      preview: rawPreview is Map
          ? SkillFetchPreviewResponse.fromJson(
              rawPreview.cast<String, dynamic>(),
            )
          : const SkillFetchPreviewResponse(),
      error: _err(json['error']),
    );
  }
}

class SkillReadFileResult {
  const SkillReadFileResult({
    this.ok = false,
    this.skillId = '',
    this.skillSlug = '',
    required this.relativePath,
    this.content = '',
    this.totalBytes = 0,
    this.readBytes = 0,
    this.truncated = false,
    this.binary = false,
    this.sha256 = '',
    this.error = '',
  });

  final bool ok;
  final String skillId;
  final String skillSlug;
  final String relativePath;
  final String content;
  final int totalBytes;
  final int readBytes;
  final bool truncated;
  final bool binary;
  final String sha256;
  final String error;

  factory SkillReadFileResult.fromJson(Map<String, dynamic> json) {
    return SkillReadFileResult(
      ok: _b(json['ok'], true),
      skillId: _s(json['skill_id']),
      skillSlug: _s(json['skill_slug']),
      relativePath: _s(json['relative_path']),
      content: _s(json['content']),
      totalBytes: _i(json['total_bytes']),
      readBytes: _i(json['read_bytes']),
      truncated: _b(json['truncated']),
      binary: _b(json['binary']),
      sha256: _s(json['sha256']),
      error: _err(json['error']),
    );
  }
}

class SkillResolveConflictResult {
  const SkillResolveConflictResult({
    this.ok = false,
    this.conflictId = '',
    this.action = '',
    this.skillId = '',
    this.skillSlug = '',
    this.targetPath = '',
    this.resultState = '',
    this.snapshotId = '',
    this.adoptedTreeSha256 = '',
    this.adoptedBundleSha256 = '',
    this.audit,
    this.configVersion = 0,
    this.error = '',
  });

  final bool ok;
  final String conflictId;
  final String action;
  final String skillId;
  final String skillSlug;
  final String targetPath;
  final String resultState;
  final String snapshotId;
  final String adoptedTreeSha256;
  final String adoptedBundleSha256;
  final SkillAuditSummary? audit;
  final int configVersion;
  final String error;

  factory SkillResolveConflictResult.fromJson(Map<String, dynamic> json) {
    final rawAudit = json['audit'];
    return SkillResolveConflictResult(
      ok: _b(json['ok'], true),
      conflictId: _s(json['conflict_id']),
      action: _s(json['action']),
      skillId: _s(json['skill_id']),
      skillSlug: _s(json['skill_slug']),
      targetPath: _s(json['target_path']),
      resultState: _s(json['result_state']),
      snapshotId: _s(json['snapshot_id']),
      adoptedTreeSha256: _s(json['adopted_tree_sha256']),
      adoptedBundleSha256: _s(json['adopted_bundle_sha256']),
      audit: rawAudit is Map
          ? SkillAuditSummary.fromJson(rawAudit.cast<String, dynamic>())
          : null,
      configVersion: _i(json['config_version']),
      error: _err(json['error']),
    );
  }
}

class SkillUpdateCheckItem {
  const SkillUpdateCheckItem({
    required this.skillId,
    required this.skillSlug,
    this.currentCommit = '',
    this.latestCommit = '',
    this.currentTreeHash = '',
    this.latestTreeHash = '',
    this.updateAvailable = false,
    this.error = '',
  });

  final String skillId;
  final String skillSlug;
  final String currentCommit;
  final String latestCommit;
  final String currentTreeHash;
  final String latestTreeHash;
  final bool updateAvailable;
  final String error;

  factory SkillUpdateCheckItem.fromJson(Map<String, dynamic> json) {
    return SkillUpdateCheckItem(
      skillId: _s(json['skill_id']),
      skillSlug: _s(json['skill_slug']),
      currentCommit: _s(json['current_commit']),
      latestCommit: _s(json['latest_commit']),
      currentTreeHash: _s(json['current_tree_hash']),
      latestTreeHash: _s(json['latest_tree_hash']),
      updateAvailable: _b(json['update_available']),
      error: _err(json['error']),
    );
  }
}

class SkillCheckUpdatesResponse {
  const SkillCheckUpdatesResponse({
    this.ok = false,
    this.checkedCount = 0,
    this.updatesFound = 0,
    this.items = const [],
    this.checkedAt,
  });

  final bool ok;
  final int checkedCount;
  final int updatesFound;
  final List<SkillUpdateCheckItem> items;
  final DateTime? checkedAt;

  factory SkillCheckUpdatesResponse.fromJson(Map<String, dynamic> json) {
    final rawItems = json['items'];
    return SkillCheckUpdatesResponse(
      ok: _b(json['ok'], true),
      checkedCount: _i(json['checked_count']),
      updatesFound: _i(json['updates_found']),
      items: rawItems is List
          ? [
              for (final item in rawItems)
                if (item is Map)
                  SkillUpdateCheckItem.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
      checkedAt: _t(json['checked_at_ms'] ?? json['checked_at']),
    );
  }
}

class SkillSnapshotMeta {
  const SkillSnapshotMeta({
    required this.id,
    this.skillId = '',
    required this.skillSlug,
    this.clientId = '',
    this.targetKey = '',
    required this.targetPath,
    this.kind = kSkillSnapshotKindApply,
    this.treeSha256 = '',
    this.fileCount = 0,
    this.totalBytes = 0,
    this.existedBefore = true,
    this.matchesCurrent = false,
    this.createdAt,
  });

  final String id;
  final String skillId;
  final String skillSlug;
  final String clientId;
  final String targetKey;
  final String targetPath;
  final String kind;
  final String treeSha256;
  final int fileCount;
  final int totalBytes;
  final bool existedBefore;
  final bool matchesCurrent;
  final DateTime? createdAt;

  factory SkillSnapshotMeta.fromJson(Map<String, dynamic> json) {
    return SkillSnapshotMeta(
      id: _s(json['id']),
      skillId: _s(json['skill_id']),
      skillSlug: _s(json['skill_slug']),
      clientId: _s(json['client_id']),
      targetKey: _s(json['target_key']),
      targetPath: _s(json['target_path']),
      kind: _s(json['kind'], kSkillSnapshotKindApply),
      treeSha256: _s(json['tree_sha256']),
      fileCount: _i(json['file_count']),
      totalBytes: _i(json['total_bytes']),
      existedBefore: _b(json['existed_before'], true),
      matchesCurrent: _b(json['matches_current']),
      createdAt: _t(json['created_at_ms'] ?? json['created_at']),
    );
  }
}

class SkillListSnapshotsResult {
  const SkillListSnapshotsResult({
    this.machineId = '',
    this.items = const [],
  });

  final String machineId;
  final List<SkillSnapshotMeta> items;

  factory SkillListSnapshotsResult.fromJson(Map<String, dynamic> json) {
    final rawItems = json['items'];
    return SkillListSnapshotsResult(
      machineId: _s(json['machine_id']),
      items: rawItems is List
          ? [
              for (final item in rawItems)
                if (item is Map)
                  SkillSnapshotMeta.fromJson(item.cast<String, dynamic>()),
            ]
          : const [],
    );
  }
}

class SkillRestoreSnapshotResult {
  const SkillRestoreSnapshotResult({
    this.ok = false,
    this.restoredId = '',
    this.skillSlug = '',
    this.targetPath = '',
    this.preRestoreSnapshotId = '',
    this.removedTarget = false,
    this.alreadyMatched = false,
    this.restoredTreeSha256 = '',
    this.error = '',
  });

  final bool ok;
  final String restoredId;
  final String skillSlug;
  final String targetPath;
  final String preRestoreSnapshotId;
  final bool removedTarget;
  final bool alreadyMatched;
  final String restoredTreeSha256;
  final String error;

  factory SkillRestoreSnapshotResult.fromJson(Map<String, dynamic> json) {
    return SkillRestoreSnapshotResult(
      ok: _b(json['ok'], true),
      restoredId: _s(json['restored_id']),
      skillSlug: _s(json['skill_slug']),
      targetPath: _s(json['target_path']),
      preRestoreSnapshotId: _s(json['pre_restore_snapshot_id']),
      removedTarget: _b(json['removed_target']),
      alreadyMatched: _b(json['already_matched']),
      restoredTreeSha256: _s(json['restored_tree_sha256']),
      error: _err(json['error']),
    );
  }
}
