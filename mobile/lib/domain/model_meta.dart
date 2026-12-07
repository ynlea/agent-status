/// 官方模型家族图标资源描述（与代理渠道图标解耦，可复用重合品牌的官方矢量资产）。
class ModelIconSpec {
  const ModelIconSpec({
    required this.familyId,
    required this.familyLabel,
    required this.assetPath,
    this.isSvg = true,
    this.isMonochrome = false,
    this.usesCurrentColor = false,
  });

  final String familyId;
  final String familyLabel;
  final String assetPath;
  final bool isSvg;
  final bool isMonochrome;
  final bool usesCurrentColor;
}

const Map<String, ModelIconSpec> _modelFamilySpecs = {
  'openai': ModelIconSpec(
    familyId: 'openai',
    familyLabel: 'OpenAI',
    assetPath: 'assets/icons/models/openai.svg',
    isMonochrome: true,
    usesCurrentColor: true,
  ),
  'claude': ModelIconSpec(
    familyId: 'claude',
    familyLabel: 'Claude',
    assetPath: 'assets/icons/agents/claude.svg',
  ),
  'gemini': ModelIconSpec(
    familyId: 'gemini',
    familyLabel: 'Gemini',
    assetPath: 'assets/icons/agents/gemini.svg',
  ),
  'gemma': ModelIconSpec(
    familyId: 'gemma',
    familyLabel: 'Gemma',
    assetPath: 'assets/icons/models/gemma.svg',
  ),
  'deepseek': ModelIconSpec(
    familyId: 'deepseek',
    familyLabel: 'DeepSeek',
    assetPath: 'assets/icons/agents/dsh.svg',
  ),
  'qwen': ModelIconSpec(
    familyId: 'qwen',
    familyLabel: 'Qwen',
    assetPath: 'assets/icons/agents/qwen.svg',
  ),
  'kimi': ModelIconSpec(
    familyId: 'kimi',
    familyLabel: 'Kimi',
    assetPath: 'assets/icons/agents/kimi.svg',
    usesCurrentColor: true,
  ),
  'zhipu': ModelIconSpec(
    familyId: 'zhipu',
    familyLabel: '智谱 GLM',
    assetPath: 'assets/icons/models/zhipu.svg',
  ),
  'grok': ModelIconSpec(
    familyId: 'grok',
    familyLabel: 'Grok',
    assetPath: 'assets/icons/agents/grok.svg',
    isMonochrome: true,
    usesCurrentColor: true,
  ),
  'meta': ModelIconSpec(
    familyId: 'meta',
    familyLabel: 'Meta Llama',
    assetPath: 'assets/icons/models/meta.svg',
  ),
  'mistral': ModelIconSpec(
    familyId: 'mistral',
    familyLabel: 'Mistral',
    assetPath: 'assets/icons/models/mistral.svg',
  ),
  'minimax': ModelIconSpec(
    familyId: 'minimax',
    familyLabel: 'MiniMax',
    assetPath: 'assets/icons/models/minimax.svg',
  ),
  'doubao': ModelIconSpec(
    familyId: 'doubao',
    familyLabel: '豆包 / Seed',
    assetPath: 'assets/icons/models/doubao.svg',
  ),
  'stepfun': ModelIconSpec(
    familyId: 'stepfun',
    familyLabel: '阶跃星辰',
    assetPath: 'assets/icons/models/stepfun.svg',
  ),
  'cohere': ModelIconSpec(
    familyId: 'cohere',
    familyLabel: 'Cohere',
    assetPath: 'assets/icons/models/cohere.svg',
  ),
  'nova': ModelIconSpec(
    familyId: 'nova',
    familyLabel: 'Amazon Nova',
    assetPath: 'assets/icons/models/nova.svg',
  ),
  'nvidia': ModelIconSpec(
    familyId: 'nvidia',
    familyLabel: 'NVIDIA',
    assetPath: 'assets/icons/models/nvidia.svg',
  ),
  'perplexity': ModelIconSpec(
    familyId: 'perplexity',
    familyLabel: 'Perplexity',
    assetPath: 'assets/icons/models/perplexity.svg',
  ),
  'hunyuan': ModelIconSpec(
    familyId: 'hunyuan',
    familyLabel: '腾讯混元',
    assetPath: 'assets/icons/models/hunyuan.svg',
  ),
  'wenxin': ModelIconSpec(
    familyId: 'wenxin',
    familyLabel: '文心一言',
    assetPath: 'assets/icons/models/wenxin.svg',
  ),
  'yi': ModelIconSpec(
    familyId: 'yi',
    familyLabel: '零一万物 Yi',
    assetPath: 'assets/icons/models/yi.svg',
    usesCurrentColor: true,
  ),
  'spark': ModelIconSpec(
    familyId: 'spark',
    familyLabel: '讯飞星火',
    assetPath: 'assets/icons/models/spark.svg',
  ),
  'baichuan': ModelIconSpec(
    familyId: 'baichuan',
    familyLabel: '百川',
    assetPath: 'assets/icons/models/baichuan.svg',
  ),
  'internlm': ModelIconSpec(
    familyId: 'internlm',
    familyLabel: '书生浦语',
    assetPath: 'assets/icons/models/internlm.svg',
  ),
  'xiaomimimo': ModelIconSpec(
    familyId: 'xiaomimimo',
    familyLabel: 'Xiaomi MiMo',
    assetPath: 'assets/icons/models/xiaomimimo.svg',
    isMonochrome: true,
    usesCurrentColor: true,
  ),
  'longcat': ModelIconSpec(
    familyId: 'longcat',
    familyLabel: 'LongCat',
    assetPath: 'assets/icons/models/longcat.svg',
    usesCurrentColor: true,
  ),
};

/// 全部已内置的官方模型家族列表（供测试与资产校验遍历）。
List<ModelIconSpec> get knownModelIconSpecs =>
    _modelFamilySpecs.values.toList(growable: false);

/// 多云/聚合中转前缀（不直接决定模型厂商，需跳过后识别真正的模型家族）。
const Set<String> _relayPrefixes = {
  'openrouter',
  'litellm',
  'bedrock',
  'vertex',
  'vertex_ai',
  'vertex-ai',
  'azure',
  'azure_ai',
  'together',
  'together_ai',
  'fireworks',
  'fireworks_ai',
  'groq',
  'deepinfra',
  'siliconflow',
  'ollama',
  'vllm',
  'lmstudio',
  'github',
  'copilot',
  'antigravity',
  'dashscope',
  'volcengine',
  'ark',
  'huggingface',
  'hf',
  'replicate',
  'cerebras',
  'sambanova',
  'nebius',
  'chutes',
  'novita',
  'ppio',
  'models',
};

/// 明确的单一模型厂商前缀映射。
const Map<String, String> _vendorPrefixToFamily = {
  'anthropic': 'claude',
  'claude': 'claude',
  'openai': 'openai',
  'google': 'gemini',
  'gemini': 'gemini',
  'deepseek': 'deepseek',
  'moonshot': 'kimi',
  'moonshotai': 'kimi',
  'kimi': 'kimi',
  'qwen': 'qwen',
  'alibaba': 'qwen',
  'tongyi': 'qwen',
  'x-ai': 'grok',
  'xai': 'grok',
  'grok': 'grok',
  'zhipu': 'zhipu',
  'zhipuai': 'zhipu',
  'z-ai': 'zhipu',
  'zai': 'zhipu',
  'bigmodel': 'zhipu',
  'meta': 'meta',
  'meta-llama': 'meta',
  'mistral': 'mistral',
  'mistralai': 'mistral',
  'minimax': 'minimax',
  'bytedance': 'doubao',
  'bytedance-seed': 'doubao',
  'doubao': 'doubao',
  'stepfun': 'stepfun',
  'cohere': 'cohere',
  'amazon': 'nova',
  'nvidia': 'nvidia',
  'perplexity': 'perplexity',
  'tencent': 'hunyuan',
  'hunyuan': 'hunyuan',
  'baidu': 'wenxin',
  'ernie': 'wenxin',
  '01-ai': 'yi',
  '01ai': 'yi',
  'xfyun': 'spark',
  'iflytek': 'spark',
  'baichuan': 'baichuan',
  'internlm': 'internlm',
  'xiaomi': 'xiaomimimo',
  'meituan': 'longcat',
};

final RegExp _reOpenAiOSeries = RegExp(
  r'(?:^|[/._:\-])o[134](?:$|[/._:\-]|mini|pro|preview|high|low|medium)',
);
final RegExp _reOpenAiGpt = RegExp(r'(?:^|[/._:\-])(?:gpt|chatgpt)(?:$|[/._:\-\d])');
final RegExp _reClaudeShort = RegExp(r'(?:^|[/._:\-])(?:sonnet|opus|haiku)(?:$|[/._:\-\d])');
final RegExp _reGlm = RegExp(r'(?:^|[/._:\-])(?:chat)?glm(?:$|[/._:\-\d])');
final RegExp _reQwen = RegExp(r'(?:^|[/._:\-])(?:qwen|qwq|qvq)(?:$|[/._:\-\d])');
final RegExp _reStep = RegExp(r'(?:^|[/._:\-])step(?:$|[/._:\-\d])');
final RegExp _reYi = RegExp(r'(?:^|[/._:\-])yi(?:$|[/._:\-\d])');
final RegExp _reNova = RegExp(r'(?:^|[/._:\-])nova(?:$|[/._:\-\d])');
final RegExp _reSeed = RegExp(r'(?:^|[/._:\-])seed(?:$|[/._:\-\d])');
final RegExp _reSonar = RegExp(r'(?:^|[/._:\-])sonar(?:$|[/._:\-\d])');
final RegExp _reSpark = RegExp(r'(?:^|[/._:\-])spark(?:$|[/._:\-\d])');
final RegExp _reCommand = RegExp(r'(?:^|[/._:\-])(?:command|c4ai)(?:$|[/._:\-\d])');
final RegExp _reMimo = RegExp(r'(?:^|[/._:\-])mimo(?:$|[/._:\-\d])');
final RegExp _reCodex = RegExp(r'(?:^|[/._:\-])codex(?:$|[/._:\-\d])');
final RegExp _reAbab = RegExp(r'(?:^|[/._:\-])abab\d');

/// 两层关键字匹配模型官方图标：
/// 1. 先按高置信系列关键字匹配模型主体（处理中转前缀及同厂商子系列，如 google/gemma）
/// 2. 未命中具体系列时，回退至非中转厂商前缀（如 openai/custom-model）
/// 3. 均未命中返回 null，由组件显示克制的通用模型兜底图标。
ModelIconSpec? resolveModelIconSpec(String rawModel) {
  final norm = rawModel.trim().toLowerCase();
  if (norm.isEmpty || norm == 'unknown' || norm == '—' || norm == '-') {
    return null;
  }

  final parts = norm.split('/').where((s) => s.trim().isNotEmpty).toList();
  final tail = parts.isNotEmpty ? parts.last : norm;

  // 提取非中转的明确厂商前缀（若存在）
  String? explicitVendorFamily;
  for (var i = 0; i < parts.length - 1; i++) {
    final seg = parts[i].trim();
    if (_relayPrefixes.contains(seg)) continue;
    final hit = _vendorPrefixToFamily[seg];
    if (hit != null) {
      explicitVendorFamily = hit;
      break;
    }
  }

  // 第一层：精确系列关键字（优先识别明确子品牌，如 Gemma / Nemotron / Llama）
  final byKeyword = _matchModelKeyword(tail) ?? _matchModelKeyword(norm);
  if (byKeyword != null) {
    // 若明确写了 openai/nova-pro 这类归属前缀且命中了跨厂短词（如 nova），以明确厂商前缀为准。
    if (explicitVendorFamily != null &&
        byKeyword == 'nova' &&
        explicitVendorFamily != 'nova') {
      return _modelFamilySpecs[explicitVendorFamily];
    }
    return _modelFamilySpecs[byKeyword];
  }

  // 第二层：明确厂商前缀兜底
  if (explicitVendorFamily != null) {
    return _modelFamilySpecs[explicitVendorFamily];
  }

  return null;
}

String? _matchModelKeyword(String s) {
  if (s.contains('gemma')) return 'gemma';
  if (s.contains('gemini')) return 'gemini';
  if (s.contains('claude') || _reClaudeShort.hasMatch(s)) return 'claude';
  if (s.contains('deepseek')) return 'deepseek';
  if (s.contains('nemotron')) return 'nvidia';
  if (s.contains('llama')) return 'meta';
  if (s.contains('mistral') ||
      s.contains('mixtral') ||
      s.contains('codestral') ||
      s.contains('devstral') ||
      s.contains('pixtral') ||
      s.contains('ministral') ||
      s.contains('magistral')) {
    return 'mistral';
  }
  if (s.contains('kimi') || s.contains('moonshot')) return 'kimi';
  if (_reQwen.hasMatch(s) || s.contains('qwen')) return 'qwen';
  if (_reGlm.hasMatch(s) || s.contains('codegeex') || s.contains('zhipu')) {
    return 'zhipu';
  }
  if (s.contains('grok')) return 'grok';
  if (s.contains('minimax') || _reAbab.hasMatch(s)) return 'minimax';
  if (s.contains('doubao') || _reSeed.hasMatch(s)) return 'doubao';
  if (s.contains('stepfun') || _reStep.hasMatch(s)) return 'stepfun';
  if (s.contains('hunyuan')) return 'hunyuan';
  if (s.contains('ernie') || s.contains('wenxin')) return 'wenxin';
  if (s.contains('baichuan')) return 'baichuan';
  if (s.contains('internlm')) return 'internlm';
  if (s.contains('longcat')) return 'longcat';
  if (_reMimo.hasMatch(s) || s.contains('xiaomimimo')) return 'xiaomimimo';
  if (s.contains('perplexity') || _reSonar.hasMatch(s)) return 'perplexity';
  if (s.contains('cohere') || _reCommand.hasMatch(s)) return 'cohere';
  if (_reSpark.hasMatch(s)) return 'spark';
  if (_reYi.hasMatch(s)) return 'yi';
  if (_reOpenAiGpt.hasMatch(s) ||
      _reOpenAiOSeries.hasMatch(s) ||
      _reCodex.hasMatch(s)) {
    return 'openai';
  }
  if (_reNova.hasMatch(s)) return 'nova';
  return null;
}
