/// 主流代理渠道的规范展示名与筛选列表辅助函数。
const Map<String, String> _knownAgentLabels = {
  'claude': 'Claude',
  'codex': 'Codex',
  'pi': 'Pi',
  'omp': 'Oh My Pi',
  'omo': 'OmO',
  'opencode': 'OpenCode',
  'gemini': 'Gemini CLI',
  'dsh': 'DeepSeek',
  'antigravity': 'Antigravity',
  'copilot': 'Copilot CLI',
  'kimi': 'Kimi',
  'qwen': 'Qwen',
  'openclaw': 'OpenClaw',
  'hermes': 'Hermes',
  'cline': 'Cline',
  'roo': 'Roo Code',
  'kilo': 'Kilo',
  'amp': 'Amp',
  'droid': 'Droid',
  'goose': 'Goose',
  'zed': 'Zed',
  'kiro': 'Kiro',
  'grok': 'Grok',
  'zcode': 'ZCode',
  'codebuddy': 'CodeBuddy',
  'workbuddy': 'WorkBuddy',
};

const List<String> defaultUsageAgentOptions = ['claude', 'codex', 'pi'];

const Map<String, String> _knownAgentShortCodes = {
  'claude': 'CL',
  'codex': 'CX',
  'pi': 'PI',
  'omp': 'OP',
  'omo': 'OM',
  'opencode': 'OC',
  'gemini': 'GM',
  'dsh': 'DS',
  'antigravity': 'AG',
  'copilot': 'CP',
  'kimi': 'KM',
  'qwen': 'QW',
  'openclaw': 'OL',
  'hermes': 'HM',
  'cline': 'CN',
  'roo': 'RO',
  'kilo': 'KL',
  'amp': 'AM',
  'droid': 'DR',
  'goose': 'GS',
  'zed': 'ZD',
  'kiro': 'KR',
  'grok': 'GK',
  'zcode': 'ZC',
  'codebuddy': 'CB',
  'workbuddy': 'WB',
};

/// 全部支持的 26 个本地代理渠道标识（按固定顺序展示）。
List<String> get knownUsageAgentSlugs =>
    _knownAgentLabels.keys.toList(growable: false);

/// 返回 2 字符高辨识度渠道微标代码（取代通用兜底图标）。
String agentShortCode(String raw) {
  final key = raw.trim().toLowerCase();
  if (key.isEmpty || key == 'unknown') return '--';
  final hit = _knownAgentShortCodes[key];
  if (hit != null) return hit;
  if (key.length == 1) return key.toUpperCase();
  return key.substring(0, 2).toUpperCase();
}

/// 返回渠道标识对应的可读名称；未知渠道自动做首字母大写兜底。
String agentDisplayName(String raw, {String emptyFallback = '未知渠道'}) {
  final key = raw.trim().toLowerCase();
  if (key.isEmpty || key == 'unknown') {
    return emptyFallback;
  }
  final known = _knownAgentLabels[key];
  if (known != null) {
    return known;
  }
  if (key.length == 1) {
    return key.toUpperCase();
  }
  return '${key[0].toUpperCase()}${key.substring(1)}';
}

/// 根据后端实际统计到的渠道列表构造下拉选项，并确保当前已选值始终有效。
List<String> buildUsageAgentOptions(
  List<String> reportedAgents,
  String? selectedAgent,
) {
  final out = <String>[];
  final seen = <String>{};
  void add(String raw) {
    final norm = raw.trim().toLowerCase();
    if (norm.isEmpty || !seen.add(norm)) return;
    out.add(norm);
  }

  for (final a in reportedAgents) {
    add(a);
  }
  if (out.isEmpty) {
    for (final a in defaultUsageAgentOptions) {
      add(a);
    }
  }
  if (selectedAgent != null && selectedAgent.trim().isNotEmpty) {
    add(selectedAgent);
  }
  return out;
}
