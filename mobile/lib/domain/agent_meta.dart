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

/// 官方代理渠道图标资源描述。
class AgentIconSpec {
  const AgentIconSpec({
    required this.assetPath,
    this.isSvg = true,
    this.isMonochrome = false,
    this.usesCurrentColor = false,
  });

  final String assetPath;

  /// true 为 SVG 矢量资源；false 为 PNG 位图（用于含 SVG 高斯模糊滤镜的官方图标）。
  final bool isSvg;

  /// 纯单色官方矢量图标（在深浅主题与选中态自动跟随前景色着色）。
  final bool isMonochrome;

  /// 混合色矢量图标中部分路径使用 currentColor，需随主题提供前景色但不覆盖品牌彩标。
  final bool usesCurrentColor;
}

const Map<String, AgentIconSpec> _knownAgentIcons = {
  'claude': AgentIconSpec(assetPath: 'assets/icons/agents/claude.svg'),
  'codex': AgentIconSpec(assetPath: 'assets/icons/agents/codex.svg'),
  'pi': AgentIconSpec(assetPath: 'assets/icons/agents/pi.svg'),
  'omp': AgentIconSpec(
    assetPath: 'assets/icons/agents/omp.svg',
    usesCurrentColor: true,
  ),
  'omo': AgentIconSpec(assetPath: 'assets/icons/agents/omo.svg'),
  'opencode': AgentIconSpec(
    assetPath: 'assets/icons/agents/opencode.svg',
    isMonochrome: true,
    usesCurrentColor: true,
  ),
  'gemini': AgentIconSpec(assetPath: 'assets/icons/agents/gemini.svg'),
  'dsh': AgentIconSpec(assetPath: 'assets/icons/agents/dsh.svg'),
  'antigravity': AgentIconSpec(
    assetPath: 'assets/icons/agents/antigravity.png',
    isSvg: false,
  ),
  'copilot': AgentIconSpec(
    assetPath: 'assets/icons/agents/copilot.svg',
    isMonochrome: true,
    usesCurrentColor: true,
  ),
  'kimi': AgentIconSpec(
    assetPath: 'assets/icons/agents/kimi.svg',
    usesCurrentColor: true,
  ),
  'qwen': AgentIconSpec(assetPath: 'assets/icons/agents/qwen.svg'),
  'openclaw': AgentIconSpec(assetPath: 'assets/icons/agents/openclaw.svg'),
  'hermes': AgentIconSpec(
    assetPath: 'assets/icons/agents/hermes.svg',
    isMonochrome: true,
    usesCurrentColor: true,
  ),
  'cline': AgentIconSpec(
    assetPath: 'assets/icons/agents/cline.svg',
    isMonochrome: true,
    usesCurrentColor: true,
  ),
  'roo': AgentIconSpec(
    assetPath: 'assets/icons/agents/roo.svg',
    isMonochrome: true,
    usesCurrentColor: true,
  ),
  'kilo': AgentIconSpec(
    assetPath: 'assets/icons/agents/kilo.svg',
    isMonochrome: true,
    usesCurrentColor: true,
  ),
  'amp': AgentIconSpec(assetPath: 'assets/icons/agents/amp.svg'),
  'droid': AgentIconSpec(
    assetPath: 'assets/icons/agents/droid.svg',
    isMonochrome: true,
    usesCurrentColor: true,
  ),
  'goose': AgentIconSpec(
    assetPath: 'assets/icons/agents/goose.svg',
    isMonochrome: true,
    usesCurrentColor: true,
  ),
  'zed': AgentIconSpec(
    assetPath: 'assets/icons/agents/zed.svg',
    isMonochrome: true,
    usesCurrentColor: true,
  ),
  'kiro': AgentIconSpec(assetPath: 'assets/icons/agents/kiro.svg'),
  'grok': AgentIconSpec(
    assetPath: 'assets/icons/agents/grok.svg',
    isMonochrome: true,
    usesCurrentColor: true,
  ),
  'zcode': AgentIconSpec(
    assetPath: 'assets/icons/agents/zcode.svg',
    isMonochrome: true,
    usesCurrentColor: true,
  ),
  'codebuddy': AgentIconSpec(assetPath: 'assets/icons/agents/codebuddy.svg'),
  'workbuddy': AgentIconSpec(
    assetPath: 'assets/icons/agents/workbuddy.png',
    isSvg: false,
  ),
};

/// 全部支持的 26 个本地代理渠道标识（按固定顺序展示）。
List<String> get knownUsageAgentSlugs =>
    _knownAgentLabels.keys.toList(growable: false);

/// 返回代理渠道对应的官方图标资源；未知渠道返回 null（由组件自动回退双字母微标）。
AgentIconSpec? agentIconSpec(String raw) {
  final key = raw.trim().toLowerCase();
  if (key.isEmpty || key == 'unknown') return null;
  return _knownAgentIcons[key];
}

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
