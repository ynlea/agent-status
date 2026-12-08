import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../domain/formatters.dart';
import '../../../domain/mcp_models.dart';
import '../../../domain/mcp_snippet_parser.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../common/glass_surface.dart';
import 'mcp_common_widgets.dart';

/// 桌面端全局网关策略编辑器。
Future<MCPGatewaySettings?> showMcpSettingsEditorSheet(
  BuildContext context, {
  required MCPGatewaySettings initial,
}) {
  return showQingyaAdaptiveSheet<MCPGatewaySettings>(
    context: context,
    desktopMaxWidth: 540,
    builder: (ctx) => _McpSettingsEditor(initial: initial),
  );
}

class _McpSettingsEditor extends StatefulWidget {
  const _McpSettingsEditor({required this.initial});

  final MCPGatewaySettings initial;

  @override
  State<_McpSettingsEditor> createState() => _McpSettingsEditorState();
}

class _McpSettingsEditorState extends State<_McpSettingsEditor> {
  late final _keyCtrl = TextEditingController(text: widget.initial.defaultServerKey);
  late final _portCtrl = TextEditingController(text: '${widget.initial.defaultListenPort}');
  late final _budgetCtrl = TextEditingController(text: '${widget.initial.toolNameBudget}');
  late final _idleStopCtrl = TextEditingController(text: '${widget.initial.idleStopMinutes}');
  late final _sessionIdleCtrl = TextEditingController(text: '${widget.initial.sessionIdleMinutes}');
  late final _drainCtrl = TextEditingController(text: '${widget.initial.drainTimeoutSec}');
  late bool _defaultEnabled = widget.initial.defaultEnabled;
  late bool _recordPayloads = widget.initial.recordCallPayloads;
  late bool _freezeTools = widget.initial.freezeSessionTools;
  String? _error;

  @override
  void dispose() {
    _keyCtrl.dispose();
    _portCtrl.dispose();
    _budgetCtrl.dispose();
    _idleStopCtrl.dispose();
    _sessionIdleCtrl.dispose();
    _drainCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final port = int.tryParse(_portCtrl.text.trim()) ?? 0;
    final budget = int.tryParse(_budgetCtrl.text.trim()) ?? 0;
    final idleStop = int.tryParse(_idleStopCtrl.text.trim()) ?? 0;
    final sessIdle = int.tryParse(_sessionIdleCtrl.text.trim()) ?? 0;
    final drain = int.tryParse(_drainCtrl.text.trim()) ?? 0;
    if (port < 1024 || port > 65535) {
      setState(() => _error = '默认监听端口必须在 1024 ~ 65535 之间');
      return;
    }
    if (budget < 16 || budget > 64) {
      setState(() => _error = '工具名长度预算必须在 16 ~ 64 之间');
      return;
    }
    if (drain < 1 || drain > 60) {
      setState(() => _error = '升级排空等待时间必须在 1 ~ 60 秒之间');
      return;
    }
    Navigator.of(context).pop(
      widget.initial.copyWith(
        defaultServerKey: _keyCtrl.text.trim().isEmpty
            ? kMCPDefaultServerKey
            : _keyCtrl.text.trim(),
        defaultListenPort: port,
        defaultEnabled: _defaultEnabled,
        toolNameBudget: budget,
        idleStopMinutes: idleStop.clamp(1, 1440),
        sessionIdleMinutes: sessIdle.clamp(1, 1440),
        recordCallPayloads: _recordPayloads,
        freezeSessionTools: _freezeTools,
        drainTimeoutSec: drain,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Material(
      type: MaterialType.transparency,
      child: SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '全局网关运行策略',
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: c.textPrimary,
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _keyCtrl,
                  decoration: const InputDecoration(
                    labelText: '默认客户端服务键名',
                    hintText: 'qingya',
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  controller: _portCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '默认回环端口',
                    hintText: '18790',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _budgetCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '工具名长度预算 (16~64)',
                    hintText: '52',
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  controller: _drainCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '升级排空上限（秒）',
                    hintText: '15',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _idleStopCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '空闲停止（分钟）',
                    hintText: '10',
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  controller: _sessionIdleCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '会话空闲回收（分钟）',
                    hintText: '30',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('新接入设备默认启用本地网关', style: TextStyle(fontSize: 13.5)),
            value: _defaultEnabled,
            onChanged: (v) => setState(() => _defaultEnabled = v),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('前缀缓存保护（冻结活跃会话工具列表）', style: TextStyle(fontSize: 13.5)),
            subtitle: const Text(
              '开启后配置变更不打断进行中的提示词缓存，需手动同步才通知客户端',
              style: TextStyle(fontSize: 11.5),
            ),
            value: _freezeTools,
            onChanged: (v) => setState(() => _freezeTools = v),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('本机留存脱敏调用明细（支持按需查看与重放）', style: TextStyle(fontSize: 13.5)),
            value: _recordPayloads,
            onChanged: (v) => setState(() => _recordPayloads = v),
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(_error!, style: TextStyle(fontSize: 12, color: c.confirm)),
          ],
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('取消'),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _submit,
                child: const Text('保存策略'),
              ),
            ],
          ),
        ],
      ),
      ),
    );
  }
}

/// 桌面端上游服务模板编辑器（简洁无冗余嵌套表单 + 类 CC-Switch 表单/JSON 双向编辑与多格式粘贴识别）。
Future<MCPUpstreamTemplate?> showMcpUpstreamEditorSheet(
  BuildContext context, {
  MCPUpstreamTemplate? initial,
  String scope = kMCPScopeGlobal,
  String? machineName,
  bool allowScopeToggle = false,
  String sheetTitle = '编辑工具服务',
}) {
  return showQingyaAdaptiveSheet<MCPUpstreamTemplate>(
    context: context,
    desktopMaxWidth: 600,
    mobileHeightFactor: 0.90,
    builder: (ctx) => _McpUpstreamEditor(
      initial: initial,
      scope: scope,
      machineName: machineName,
      allowScopeToggle: allowScopeToggle,
      sheetTitle: sheetTitle,
    ),
  );
}

class _KvEntryControllers {
  _KvEntryControllers({String key = '', String value = ''})
      : keyCtrl = TextEditingController(text: key),
        valueCtrl = TextEditingController(text: value);

  final TextEditingController keyCtrl;
  final TextEditingController valueCtrl;

  void dispose() {
    keyCtrl.dispose();
    valueCtrl.dispose();
  }
}

class _McpUpstreamEditor extends StatefulWidget {
  const _McpUpstreamEditor({
    this.initial,
    required this.scope,
    this.machineName,
    this.allowScopeToggle = false,
    required this.sheetTitle,
  });

  final MCPUpstreamTemplate? initial;
  final String scope;
  final String? machineName;
  final bool allowScopeToggle;
  final String sheetTitle;

  @override
  State<_McpUpstreamEditor> createState() => _McpUpstreamEditorState();
}

class _McpUpstreamEditorState extends State<_McpUpstreamEditor> {
  late final _idCtrl = TextEditingController(text: widget.initial?.id ?? '');
  late final _titleCtrl =
      TextEditingController(text: widget.initial?.title ?? '');
  late final _descCtrl =
      TextEditingController(text: widget.initial?.description ?? '');
  late String _scope = widget.scope;
  late String _transport =
      widget.initial?.transport ?? kMCPTransportStreamableHTTP;
  late String _shareScope = widget.initial?.shareScope ?? '';
  late String _sleepPolicy =
      widget.initial?.sleepPolicy ?? kMCPSleepPolicyOnDemand;
  late bool _enabled = widget.initial?.enabled ?? true;
  late final _urlCtrl = TextEditingController(text: widget.initial?.url ?? '');
  late final _cmdCtrl =
      TextEditingController(text: widget.initial?.command ?? '');
  late final _argsCtrl = TextEditingController(
    text: (widget.initial?.args ?? const []).join(' '),
  );
  late final _cwdCtrl = TextEditingController(text: widget.initial?.cwd ?? '');
  late final _allowCtrl = TextEditingController(
    text: (widget.initial?.tools.allow ?? const []).join(', '),
  );
  late final _denyCtrl = TextEditingController(
    text: (widget.initial?.tools.deny ?? const []).join(', '),
  );
  late final _agentsCtrl = TextEditingController(
    text: (widget.initial?.agents.only ?? const []).join(', '),
  );
  late final _idleSleepCtrl = TextEditingController(
    text: widget.initial?.idleSleepSec?.toString() ?? '',
  );

  // 结构化键值对行（请求头 & 环境变量）
  late final List<_KvEntryControllers> _headerRows = [
    for (final e in (widget.initial?.headers ?? const <String, String>{}).entries)
      _KvEntryControllers(key: e.key, value: e.value),
  ];
  late final List<_KvEntryControllers> _envRows = [
    for (final e in (widget.initial?.env ?? const <String, String>{}).entries)
      _KvEntryControllers(key: e.key, value: e.value),
  ];

  // 本地托管进程配置（不含 Docker）
  late bool _managedEnabled = widget.initial?.managed?.enabled == true;
  late String _managedRuntime =
      widget.initial?.managed?.runtime.isNotEmpty == true
          ? widget.initial!.managed!.runtime
          : kMCPManagedRuntimePython;
  late final _managedCmdCtrl =
      TextEditingController(text: widget.initial?.managed?.command ?? '');
  late final _managedArgsCtrl = TextEditingController(
    text: (widget.initial?.managed?.args ?? const []).join(' '),
  );
  late final _managedCwdCtrl =
      TextEditingController(text: widget.initial?.managed?.cwd ?? '');
  late final _managedReadyCtrl =
      TextEditingController(text: widget.initial?.managed?.readyUrl ?? '');

  // 双模式编辑：false = 表单模式，true = JSON / 粘贴识别模式（类 CC-Switch 双向同步）
  bool _jsonMode = false;
  final _snippetCtrl = TextEditingController();
  McpSnippetParseResult? _snippetParse;
  int _selectedCandidateIndex = 0;
  String? _quickNotice;

  bool _idManuallyEdited = false;
  late bool _showAdvanced = _hasCustomAdvancedConfig(widget.initial);
  String? _error;

  static bool _hasCustomAdvancedConfig(MCPUpstreamTemplate? init) {
    if (init == null) return false;
    return init.description.isNotEmpty ||
        init.shareScope.isNotEmpty ||
        (init.sleepPolicy.isNotEmpty &&
            init.sleepPolicy != kMCPSleepPolicyOnDemand) ||
        init.idleSleepSec != null ||
        init.managed?.enabled == true ||
        init.tools.allow.isNotEmpty ||
        init.tools.deny.isNotEmpty ||
        init.agents.only.isNotEmpty;
  }

  @override
  void initState() {
    super.initState();
    _idManuallyEdited = widget.initial != null;
  }

  @override
  void dispose() {
    _idCtrl.dispose();
    _titleCtrl.dispose();
    _descCtrl.dispose();
    _urlCtrl.dispose();
    _cmdCtrl.dispose();
    _argsCtrl.dispose();
    _cwdCtrl.dispose();
    _allowCtrl.dispose();
    _denyCtrl.dispose();
    _agentsCtrl.dispose();
    _idleSleepCtrl.dispose();
    _managedCmdCtrl.dispose();
    _managedArgsCtrl.dispose();
    _managedCwdCtrl.dispose();
    _managedReadyCtrl.dispose();
    _snippetCtrl.dispose();
    for (final row in _headerRows) {
      row.dispose();
    }
    for (final row in _envRows) {
      row.dispose();
    }
    super.dispose();
  }

  Map<String, String> _collectKv(List<_KvEntryControllers> rows) {
    final map = <String, String>{};
    for (final row in rows) {
      final k = row.keyCtrl.text.trim();
      if (k.isEmpty) continue;
      map[k] = row.valueCtrl.text.trim();
    }
    return map;
  }

  void _replaceKvRows(
    List<_KvEntryControllers> target,
    Map<String, String> source,
  ) {
    for (final r in target) {
      r.dispose();
    }
    target
      ..clear()
      ..addAll([
        for (final e in source.entries)
          _KvEntryControllers(key: e.key, value: e.value),
      ]);
  }

  List<String> _splitCsv(String raw) => raw
      .split(',')
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();

  List<String> _splitArgs(String raw) => splitShellCommand(raw);

  void _onTitleChanged(String value) {
    if (widget.initial == null && !_idManuallyEdited) {
      final derived = slugifyMcpId(value);
      if (derived.isNotEmpty) {
        _idCtrl.text = derived;
      }
    }
    setState(() {});
  }

  /// 在启动命令框中直接粘贴完整命令行（如 `npx -y @upstash/context7-mcp`）时自动拆分参数。
  void _onCommandChanged(String value) {
    if (value.contains(' ') && _argsCtrl.text.trim().isEmpty) {
      final parts = splitShellCommand(value);
      if (parts.length > 1) {
        _cmdCtrl.text = parts.first;
        _cmdCtrl.selection =
            TextSelection.collapsed(offset: _cmdCtrl.text.length);
        _argsCtrl.text = parts.sublist(1).join(' ');
        if (widget.initial == null && _idCtrl.text.trim().isEmpty) {
          final parsed = parseMcpServiceSnippets(value);
          if (parsed.ok && parsed.items.first.id.isNotEmpty) {
            _idCtrl.text = parsed.items.first.id;
            if (_titleCtrl.text.trim().isEmpty) {
              _titleCtrl.text = parsed.items.first.title;
            }
          }
        }
      }
    }
    setState(() {});
  }

  bool get _hasFormDraft =>
      _urlCtrl.text.trim().isNotEmpty || _cmdCtrl.text.trim().isNotEmpty;

  void _switchMode(bool toJson) {
    if (_jsonMode == toJson) return;
    if (toJson) {
      if (_hasFormDraft) {
        final formatted = formatMcpServiceAsJson(
          id: _idCtrl.text.trim(),
          transport: _transport,
          url: _urlCtrl.text.trim(),
          headers: _collectKv(_headerRows),
          command: _cmdCtrl.text.trim(),
          args: _splitArgs(_argsCtrl.text),
          cwd: _cwdCtrl.text.trim(),
          env: _collectKv(_envRows),
        );
        _snippetCtrl.text = formatted;
        _snippetParse = parseMcpServiceSnippets(formatted);
        _selectedCandidateIndex = 0;
      } else if (_snippetCtrl.text.trim().isNotEmpty) {
        _snippetParse = parseMcpServiceSnippets(_snippetCtrl.text);
      }
      setState(() {
        _jsonMode = true;
        _error = null;
      });
    } else {
      // 切回表单时，若粘贴区已有可识别内容则自动同步到表单
      if (_snippetCtrl.text.trim().isNotEmpty) {
        final res = parseMcpServiceSnippets(_snippetCtrl.text);
        if (res.ok) {
          final idx = _selectedCandidateIndex.clamp(0, res.items.length - 1);
          _applyParsedCandidate(res.items[idx], switchToForm: true);
          return;
        }
      }
      setState(() {
        _jsonMode = false;
        _error = null;
      });
    }
  }

  void _onSnippetChanged(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      setState(() {
        _snippetParse = null;
        _selectedCandidateIndex = 0;
        _error = null;
      });
      return;
    }
    final res = parseMcpServiceSnippets(trimmed);
    setState(() {
      _snippetParse = res;
      _selectedCandidateIndex = 0;
      _error = null;
    });
  }

  Future<void> _pasteFromClipboard({required bool autoFillForm}) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = data?.text?.trim() ?? '';
    if (!mounted) return;
    if (raw.isEmpty) {
      setState(() => _error = '剪贴板里暂时没有可识别的文本');
      return;
    }
    _snippetCtrl.text = raw;
    final res = parseMcpServiceSnippets(raw);
    if (!res.ok) {
      setState(() {
        _jsonMode = true;
        _snippetParse = res;
        _error = res.error;
      });
      return;
    }
    if (autoFillForm && res.items.length == 1) {
      _applyParsedCandidate(res.items.first, switchToForm: true);
    } else {
      setState(() {
        _jsonMode = true;
        _snippetParse = res;
        _selectedCandidateIndex = 0;
        _error = null;
      });
    }
  }

  void _formatSnippetJson() {
    final res = parseMcpServiceSnippets(_snippetCtrl.text);
    if (!res.ok) {
      setState(() => _error = res.error);
      return;
    }
    final idx = _selectedCandidateIndex.clamp(0, res.items.length - 1);
    final item = res.items[idx];
    final formatted = formatMcpServiceAsJson(
      id: item.id,
      transport: item.transport,
      url: item.url,
      headers: item.headers,
      command: item.command,
      args: item.args,
      cwd: item.cwd,
      env: item.env,
    );
    _snippetCtrl.text = formatted;
    setState(() {
      _snippetParse = parseMcpServiceSnippets(formatted);
      _selectedCandidateIndex = 0;
      _error = null;
    });
  }

  void _applyParsedCandidate(
    ParsedMcpServiceSnippet item, {
    required bool switchToForm,
  }) {
    setState(() {
      _error = null;
      if (item.title.isNotEmpty) {
        _titleCtrl.text = item.title;
      }
      if (widget.initial == null && item.id.isNotEmpty) {
        _idCtrl.text = item.id;
        _idManuallyEdited = true;
      }
      _transport = item.transport;
      if (item.transport == kMCPTransportStdio) {
        _cmdCtrl.text = item.command;
        _argsCtrl.text = item.args.join(' ');
        _cwdCtrl.text = item.cwd;
        _replaceKvRows(_envRows, item.env);
      } else {
        _urlCtrl.text = item.url;
        _replaceKvRows(_headerRows, item.headers);
      }
      if (switchToForm) {
        _jsonMode = false;
      }
      _quickNotice =
          '已从 ${item.sourceFormat} 自动填入「${item.id.isNotEmpty ? item.id : item.title}」，核对后即可保存';
    });
  }

  void _submit() {
    // 支持在 JSON / 粘贴模式下直接点「保存服务」，免去多余切换步骤
    if (_jsonMode) {
      final res = parseMcpServiceSnippets(_snippetCtrl.text);
      if (!res.ok) {
        setState(() => _error = res.error ?? '请先粘贴有效的配置内容');
        return;
      }
      final idx = _selectedCandidateIndex.clamp(0, res.items.length - 1);
      final item = res.items[idx];
      if (widget.initial == null && item.id.isNotEmpty) {
        _idCtrl.text = item.id;
      }
      if (item.title.isNotEmpty && _titleCtrl.text.trim().isEmpty) {
        _titleCtrl.text = item.title;
      }
      _transport = item.transport;
      if (item.transport == kMCPTransportStdio) {
        _cmdCtrl.text = item.command;
        _argsCtrl.text = item.args.join(' ');
        _cwdCtrl.text = item.cwd;
        _replaceKvRows(_envRows, item.env);
      } else {
        _urlCtrl.text = item.url;
        _replaceKvRows(_headerRows, item.headers);
      }
    }

    final id = _idCtrl.text.trim().toLowerCase();
    if (!validMcpSlug(id)) {
      setState(() {
        _jsonMode = false;
        _error = '服务标识需以小写字母或数字开头，仅支持 a-z、0-9、-、_';
      });
      return;
    }
    if (_transport == kMCPTransportStdio && _cmdCtrl.text.trim().isEmpty) {
      setState(() => _error = 'STDIO 模式必须填写启动命令');
      return;
    }
    if (_transport != kMCPTransportStdio && _urlCtrl.text.trim().isEmpty) {
      setState(() => _error = '远程模式必须填写端点地址');
      return;
    }
    if (_managedEnabled && _managedCmdCtrl.text.trim().isEmpty) {
      setState(() => _error = '已启用本机托管进程，请填写启动命令');
      return;
    }
    final idleSec = int.tryParse(_idleSleepCtrl.text.trim());
    final existingManaged = widget.initial?.managed;
    Navigator.of(context).pop(
      MCPUpstreamTemplate(
        id: id,
        scope: _scope,
        title: _titleCtrl.text.trim(),
        description: _descCtrl.text.trim(),
        icon: widget.initial?.icon ?? '',
        transport: _transport,
        command: _cmdCtrl.text.trim(),
        args: _splitArgs(_argsCtrl.text),
        cwd: _cwdCtrl.text.trim(),
        env: _collectKv(_envRows),
        url: _urlCtrl.text.trim(),
        headers: _collectKv(_headerRows),
        shareScope: _shareScope,
        tools: MCPToolFilterRules(
          allow: _splitCsv(_allowCtrl.text),
          deny: _splitCsv(_denyCtrl.text),
        ),
        agents: MCPAgentVisibilityRules(only: _splitCsv(_agentsCtrl.text)),
        startupTimeoutSec: widget.initial?.startupTimeoutSec ?? 0,
        enabled: _enabled,
        sleepPolicy: _sleepPolicy,
        idleSleepSec: idleSec,
        managed: _managedEnabled
            ? (existingManaged ?? const MCPManagedProcessConfig()).copyWith(
                enabled: true,
                runtime: _managedRuntime,
                command: _managedCmdCtrl.text.trim(),
                args: _splitArgs(_managedArgsCtrl.text),
                cwd: _managedCwdCtrl.text.trim(),
                readyUrl: _managedReadyCtrl.text.trim(),
              )
            : null,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final isNew = widget.initial == null;
    final previewIcon = mcpServiceSemanticIcon(
      _idCtrl.text.trim(),
      _titleCtrl.text.trim(),
      _transport,
    );

    return Material(
      type: MaterialType.transparency,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
        // 1. 精简顶栏：服务语义标 + 标题 + 表单 / JSON 双向切换 + 关闭
          Padding(
            padding: const EdgeInsets.fromLTRB(22, 18, 14, 14),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final narrow = constraints.maxWidth < 440;
                return Row(
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: c.surfaceSubtle,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Icon(previewIcon, size: 17, color: c.textPrimary),
                    ),
                    const SizedBox(width: 11),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            widget.sheetTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 15.5,
                              fontWeight: FontWeight.w700,
                              color: c.textPrimary,
                              letterSpacing: -0.2,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            isNew ? '手填或直接粘贴配置片段均可接入' : '保存后自动同步至在线设备',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: c.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    SegmentedToggle<bool>(
                      compact: true,
                      value: _jsonMode,
                      options: [
                        const (false, '表单'),
                        (true, narrow ? 'JSON' : 'JSON / 粘贴'),
                      ],
                      onChanged: _switchMode,
                    ),
                    const SizedBox(width: 4),
                    IconButton(
                      tooltip: '关闭',
                      visualDensity: VisualDensity.compact,
                      onPressed: () => Navigator.of(context).pop(),
                      icon: Icon(
                        Icons.close_rounded,
                        size: 19,
                        color: c.textSecondary,
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
          Divider(height: 1, color: c.divider),

          // 2. 主体内容：表单模式 / JSON 粘贴识别模式
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(22, 16, 22, 18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_jsonMode)
                    _buildJsonPasteView(c)
                  else
                    _buildFormView(c, isNew),
                  if (_error != null) ...[
                    const SizedBox(height: 14),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 9,
                      ),
                      decoration: BoxDecoration(
                        color: c.confirmSoft,
                        borderRadius: BorderRadius.circular(QingyaRadius.sm),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.error_outline_rounded,
                            size: 15,
                            color: c.confirm,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _error!,
                              style: TextStyle(
                                fontSize: 12,
                                color: c.confirm,
                                height: 1.35,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),

          // 3. 简洁底栏：启用开关 + 取消 / 保存服务
          Divider(height: 1, color: c.divider),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 11, 20, 14),
            child: Row(
              children: [
                Transform.scale(
                  scale: 0.88,
                  alignment: Alignment.centerLeft,
                  child: Switch(
                    value: _enabled,
                    onChanged: (v) => setState(() => _enabled = v),
                  ),
                ),
                const SizedBox(width: 4),
                Text(
                  _enabled ? '保存后启用' : '先停用',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                    color: _enabled ? c.textSecondary : c.textTertiary,
                  ),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  style: TextButton.styleFrom(
                    foregroundColor: c.textSecondary,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                  ),
                  child: const Text('取消'),
                ),
                const SizedBox(width: 8),
                McpSoftActionButton(
                  label: '保存服务',
                  primary: true,
                  onTap: _submit,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 模式 A：无冗余嵌套边框、静态顶标签的简洁可视化表单。
  Widget _buildFormView(QingyaPalette c, bool isNew) {
    final isStdio = _transport == kMCPTransportStdio;
    final advancedSummary = [
      mcpSleepPolicyLabel(_sleepPolicy),
      if (_shareScope.isNotEmpty) mcpShareScopeLabel(_shareScope),
      if (_managedEnabled) '托管进程',
      if (_allowCtrl.text.trim().isNotEmpty ||
          _denyCtrl.text.trim().isNotEmpty ||
          _agentsCtrl.text.trim().isNotEmpty)
        '已设过滤',
    ].join(' · ');

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 顶部单行快捷粘贴条（新建时展示：一键剪贴板识别或切入粘贴区）
        if (isNew) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: _quickNotice != null
                  ? c.doneSoft
                  : c.surfaceSubtle.withValues(alpha: c.isDark ? 0.55 : 0.72),
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
            ),
            child: Row(
              children: [
                Icon(
                  _quickNotice != null
                      ? Icons.check_circle_outline_rounded
                      : Icons.content_paste_go_rounded,
                  size: 15,
                  color: _quickNotice != null ? c.done : c.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _quickNotice ?? '支持粘贴 JSON / TOML / npx 命令自动识别',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color:
                          _quickNotice != null ? c.done : c.textSecondary,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                _InlineGhostPill(
                  label: '剪贴板识别',
                  onTap: () => unawaited(_pasteFromClipboard(autoFillForm: true)),
                ),
                const SizedBox(width: 6),
                _InlineGhostPill(
                  label: '粘贴片段',
                  onTap: () => _switchMode(true),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
        ],

        // 传输协议（HTTP / SSE / STDIO 一键直切）+ 适用范围
        Wrap(
          spacing: 12,
          runSpacing: 10,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SegmentedToggle<String>(
              compact: true,
              value: _transport,
              options: const [
                (kMCPTransportStreamableHTTP, 'HTTP'),
                (kMCPTransportSSE, 'SSE'),
                (kMCPTransportStdio, 'STDIO'),
              ],
              onChanged: (next) => setState(() {
                _transport = next;
                _error = null;
              }),
            ),
            if (isNew && widget.allowScopeToggle)
              SegmentedToggle<String>(
                compact: true,
                value: _scope.isEmpty ? '' : kMCPScopeGlobal,
                options: [
                  const (kMCPScopeGlobal, '全设备'),
                  (
                    '',
                    widget.machineName != null &&
                            widget.machineName!.isNotEmpty
                        ? '仅 ${widget.machineName}'
                        : '仅此设备',
                  ),
                ],
                onChanged: (nextScope) => setState(() => _scope = nextScope),
              ),
          ],
        ),
        const SizedBox(height: 16),

        // 服务名称 + 服务标识
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: _CleanFormField(
                label: '服务名称',
                controller: _titleCtrl,
                hintText: '如 Context7 文档库',
                onChanged: _onTitleChanged,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: _CleanFormField(
                label: '服务标识',
                trailingHint: isNew ? '自动生成' : '不可更改',
                controller: _idCtrl,
                enabled: isNew,
                monospace: true,
                hintText: 'context7',
                onChanged: (_) {
                  _idManuallyEdited = true;
                  setState(() {});
                },
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),

        // 连接信息（直接平铺在面板上，不再嵌套灰底边框盒）
        if (isStdio) ...[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 2,
                child: _CleanFormField(
                  label: '启动命令',
                  controller: _cmdCtrl,
                  monospace: true,
                  hintText: 'npx / uvx / python3',
                  onChanged: _onCommandChanged,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                flex: 3,
                child: _CleanFormField(
                  label: '启动参数',
                  controller: _argsCtrl,
                  monospace: true,
                  hintText: '-y @upstash/context7-mcp',
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          _CleanFormField(
            label: '工作目录',
            trailingHint: '可选，支持 \${PROJECT_ROOT}',
            controller: _cwdCtrl,
            monospace: true,
            hintText: '留空默认当前目录',
          ),
          const SizedBox(height: 14),
          _CleanKvRowsEditor(
            label: '环境变量',
            hint: '支持 \${secret:名称}',
            keyHint: 'API_KEY',
            valueHint: '\${secret:MY_KEY}',
            rows: _envRows,
            onAdd: () => setState(() => _envRows.add(_KvEntryControllers())),
            onRemove: (idx) {
              setState(() {
                _envRows.removeAt(idx).dispose();
              });
            },
          ),
        ] else ...[
          _CleanFormField(
            label: '端点地址',
            trailingHint:
                _transport == kMCPTransportSSE ? 'SSE 流端点' : 'Streamable HTTP',
            controller: _urlCtrl,
            monospace: true,
            hintText: 'https://mcp.example.com/mcp',
          ),
          const SizedBox(height: 14),
          _CleanKvRowsEditor(
            label: '请求头',
            hint: '支持 \${secret:名称}',
            keyHint: 'Authorization',
            valueHint: 'Bearer \${secret:CONTEXT7_API_KEY}',
            rows: _headerRows,
            onAdd: () =>
                setState(() => _headerRows.add(_KvEntryControllers())),
            onRemove: (idx) {
              setState(() {
                _headerRows.removeAt(idx).dispose();
              });
            },
          ),
        ],

        const SizedBox(height: 16),
        Divider(height: 1, color: c.divider),

        // 无外框高级选项折叠区
        InkWell(
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          onTap: () => setState(() => _showAdvanced = !_showAdvanced),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Row(
              children: [
                Text(
                  '高级选项',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    advancedSummary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.right,
                    style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                  ),
                ),
                const SizedBox(width: 4),
                Icon(
                  _showAdvanced
                      ? Icons.keyboard_arrow_up_rounded
                      : Icons.keyboard_arrow_down_rounded,
                  size: 18,
                  color: c.textTertiary,
                ),
              ],
            ),
          ),
        ),
        if (_showAdvanced) ...[
          const SizedBox(height: 4),
          _CleanFormField(
            label: '简介说明',
            trailingHint: '可选',
            controller: _descCtrl,
            hintText: '一句话描述这个工具服务的用途',
          ),
          const SizedBox(height: 14),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                flex: 3,
                child: _CleanOptionPills<String>(
                  label: '休眠策略',
                  value: _sleepPolicy.isEmpty
                      ? kMCPSleepPolicyOnDemand
                      : _sleepPolicy,
                  options: const [
                    (kMCPSleepPolicyOnDemand, '按需唤醒'),
                    (kMCPSleepPolicyAlwaysOn, '常驻运行'),
                    (kMCPSleepPolicyManual, '手动启停'),
                  ],
                  onChanged: (v) => setState(() => _sleepPolicy = v),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                flex: 2,
                child: _CleanFormField(
                  label: '空闲休眠（秒）',
                  controller: _idleSleepCtrl,
                  keyboardType: TextInputType.number,
                  monospace: true,
                  hintText: '默认 600',
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          _CleanOptionPills<String>(
            label: '实例复用方式',
            value: _shareScope,
            options: const [
              ('', '自动默认'),
              (kMCPShareScopeGlobal, '全局复用'),
              (kMCPShareScopeProject, '按项目复用'),
              (kMCPShareScopeSession, '按会话隔离'),
            ],
            onChanged: (v) => setState(() => _shareScope = v),
          ),
          if (!isStdio || _managedEnabled) ...[
            const SizedBox(height: 14),
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '由网关托管启动本机进程',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                          color: c.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '按需拉起、健康探测、内存采集与空闲休眠',
                        style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                Transform.scale(
                  scale: 0.88,
                  alignment: Alignment.centerRight,
                  child: Switch(
                    value: _managedEnabled,
                    onChanged: (v) => setState(() => _managedEnabled = v),
                  ),
                ),
              ],
            ),
            if (_managedEnabled) ...[
              const SizedBox(height: 12),
              _CleanOptionPills<String>(
                label: '运行环境',
                value: _managedRuntime,
                options: const [
                  (kMCPManagedRuntimeBinary, '二进制'),
                  (kMCPManagedRuntimePython, 'Python'),
                  (kMCPManagedRuntimeNode, 'Node.js'),
                  (kMCPManagedRuntimeScript, '脚本'),
                ],
                onChanged: (v) => setState(() => _managedRuntime = v),
              ),
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    flex: 2,
                    child: _CleanFormField(
                      label: '托管启动命令',
                      controller: _managedCmdCtrl,
                      monospace: true,
                      hintText: 'python3',
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    flex: 3,
                    child: _CleanFormField(
                      label: '托管参数',
                      controller: _managedArgsCtrl,
                      monospace: true,
                      hintText: '-m server',
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: _CleanFormField(
                      label: '托管工作目录',
                      controller: _managedCwdCtrl,
                      monospace: true,
                      hintText: '可选',
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _CleanFormField(
                      label: '就绪探测地址',
                      controller: _managedReadyCtrl,
                      monospace: true,
                      hintText: 'http://127.0.0.1:19801/health',
                    ),
                  ),
                ],
              ),
            ],
          ],
          const SizedBox(height: 14),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _CleanFormField(
                  label: '工具白名单',
                  trailingHint: '逗号分隔',
                  controller: _allowCtrl,
                  monospace: true,
                  hintText: '留空全部允许',
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _CleanFormField(
                  label: '工具黑名单',
                  trailingHint: '逗号分隔',
                  controller: _denyCtrl,
                  monospace: true,
                  hintText: '如 delete_repo',
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          _CleanFormField(
            label: '仅指定客户端可见',
            trailingHint: '逗号分隔，留空全部可见',
            controller: _agentsCtrl,
            monospace: true,
            hintText: 'claude-code, codex',
          ),
        ],
      ],
    );
  }

  /// 模式 B：类 CC-Switch 的直接配置编辑与万能粘贴识别视图。
  Widget _buildJsonPasteView(QingyaPalette c) {
    final res = _snippetParse;
    final items = res?.items ?? const <ParsedMcpServiceSnippet>[];
    final activeItem = items.isNotEmpty
        ? items[_selectedCandidateIndex.clamp(0, items.length - 1)]
        : null;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '直接粘贴 JSON / JSONC、Codex TOML、npx/uvx 命令或 URL',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: c.textTertiary),
              ),
            ),
            const SizedBox(width: 8),
            _InlineGhostPill(
              label: '粘贴剪贴板',
              icon: Icons.content_paste_rounded,
              onTap: () => unawaited(_pasteFromClipboard(autoFillForm: false)),
            ),
            const SizedBox(width: 6),
            _InlineGhostPill(
              label: '格式化',
              onTap: _formatSnippetJson,
            ),
          ],
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _snippetCtrl,
          onChanged: _onSnippetChanged,
          minLines: 8,
          maxLines: 12,
          style: qingyaMonoStyle(
            size: 12,
            color: c.textPrimary,
            height: 1.55,
            tabular: false,
          ),
          decoration: InputDecoration(
            filled: true,
            fillColor: c.isDark
                ? c.scaffold
                : c.scaffold.withValues(alpha: 0.78),
            hintText:
                '{\n'
                '  "mcpServers": {\n'
                '    "context7": {\n'
                '      "url": "https://mcp.context7.com/mcp"\n'
                '    }\n'
                '  }\n'
                '}\n'
                '// 也支持直接粘贴 npx -y ... / [mcp_servers.xxx] / 远程 URL',
            hintStyle: qingyaMonoStyle(
              size: 11.5,
              color: c.textTertiary.withValues(alpha: 0.72),
              height: 1.55,
              tabular: false,
            ),
            contentPadding: const EdgeInsets.all(14),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              borderSide: BorderSide(color: c.hairline, width: 0.85),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              borderSide: BorderSide(
                color: c.primary.withValues(alpha: 0.75),
                width: 1.25,
              ),
            ),
          ),
        ),
        const SizedBox(height: 12),

        // 一次粘贴多个服务时，提供简洁的服务切换胶囊
        if (items.length > 1) ...[
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                '检测到 ${items.length} 个服务，选择其一：',
                style: TextStyle(fontSize: 11.5, color: c.textTertiary),
              ),
              for (var i = 0; i < items.length; i++)
                InkWell(
                  borderRadius: BorderRadius.circular(QingyaRadius.pill),
                  onTap: () => setState(() => _selectedCandidateIndex = i),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: i == _selectedCandidateIndex
                          ? c.primarySoft
                          : c.surfaceSubtle,
                      borderRadius: BorderRadius.circular(QingyaRadius.pill),
                      border: Border.all(
                        color: i == _selectedCandidateIndex
                            ? c.primary.withValues(alpha: 0.5)
                            : Colors.transparent,
                      ),
                    ),
                    child: Text(
                      items[i].id.isNotEmpty ? items[i].id : items[i].title,
                      style: qingyaMonoStyle(
                        size: 11,
                        weight: FontWeight.w600,
                        color: i == _selectedCandidateIndex
                            ? c.primary
                            : c.textSecondary,
                        tabular: false,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
        ],

        // 实时识别状态预览条
        if (activeItem != null)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: c.doneSoft,
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
            ),
            child: Row(
              children: [
                Icon(Icons.check_circle_rounded, size: 15, color: c.done),
                const SizedBox(width: 8),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(
                          text: '已识别 (${activeItem.sourceFormat}) · ',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: c.done,
                          ),
                        ),
                        TextSpan(
                          text:
                              '${activeItem.id.isNotEmpty ? activeItem.id : '未命名'} · '
                              '${mcpTransportLabel(activeItem.transport).toUpperCase()} · '
                              '${activeItem.summaryEndpoint}',
                          style: qingyaMonoStyle(
                            size: 11.5,
                            color: c.done,
                            tabular: false,
                          ),
                        ),
                      ],
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                _InlineGhostPill(
                  label: '填入表单',
                  accent: c.done,
                  onTap: () => _applyParsedCandidate(
                    activeItem,
                    switchToForm: true,
                  ),
                ),
              ],
            ),
          )
        else if (res != null && res.error != null)
          Row(
            children: [
              Icon(Icons.info_outline_rounded, size: 14, color: c.working),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  res.error!,
                  style: TextStyle(fontSize: 12, color: c.working),
                ),
              ),
            ],
          )
        else
          Text(
            '粘贴完成后可直接点右下角「保存服务」，或点「填入表单」微调细节。',
            style: TextStyle(fontSize: 11.5, color: c.textTertiary),
          ),
      ],
    );
  }
}

/// 静态顶标签 + 通透凹陷输入槽（彻底告别切框悬浮标签）。
class _CleanFormField extends StatelessWidget {
  const _CleanFormField({
    required this.label,
    required this.controller,
    this.trailingHint,
    this.hintText,
    this.monospace = false,
    this.enabled = true,
    this.keyboardType,
    this.onChanged,
  });

  final String label;
  final TextEditingController controller;
  final String? trailingHint;
  final String? hintText;
  final bool monospace;
  final bool enabled;
  final TextInputType? keyboardType;
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final textStyle = monospace
        ? qingyaMonoStyle(
            size: 12.5,
            color: enabled ? c.textPrimary : c.textTertiary,
            tabular: false,
          )
        : TextStyle(
            fontSize: 13,
            color: enabled ? c.textPrimary : c.textTertiary,
          );

    final hasCjkHint =
        hintText != null && RegExp(r'[^\x00-\x7F]').hasMatch(hintText!);
    final hintStyle = (monospace && !hasCjkHint)
        ? qingyaMonoStyle(
            size: 12,
            color: c.textTertiary.withValues(alpha: 0.72),
            tabular: false,
          )
        : TextStyle(
            fontSize: 12.5,
            color: c.textTertiary.withValues(alpha: 0.75),
          );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: c.textSecondary,
              ),
            ),
            if (trailingHint != null && trailingHint!.isNotEmpty) ...[
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  trailingHint!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: TextStyle(fontSize: 11, color: c.textTertiary),
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 6),
        TextField(
          controller: controller,
          enabled: enabled,
          keyboardType: keyboardType,
          onChanged: onChanged,
          style: textStyle,
          decoration: InputDecoration(
            isDense: true,
            filled: true,
            fillColor: enabled
                ? (c.isDark ? c.scaffold : c.scaffold.withValues(alpha: 0.72))
                : c.surfaceSubtle.withValues(alpha: 0.55),
            hintText: hintText,
            hintStyle: hintStyle,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 11,
              vertical: 10,
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              borderSide: BorderSide(
                color: c.hairline.withValues(alpha: c.isDark ? 0.85 : 0.9),
                width: 0.85,
              ),
            ),
            disabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              borderSide: BorderSide(
                color: c.hairline.withValues(alpha: 0.45),
                width: 0.8,
              ),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              borderSide: BorderSide(
                color: c.primary.withValues(alpha: 0.78),
                width: 1.25,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 简洁结构化键值对行编辑器（请求头 / 环境变量）：空态极轻，按需逐行增删。
class _CleanKvRowsEditor extends StatelessWidget {
  const _CleanKvRowsEditor({
    required this.label,
    required this.hint,
    required this.keyHint,
    required this.valueHint,
    required this.rows,
    required this.onAdd,
    required this.onRemove,
  });

  final String label;
  final String hint;
  final String keyHint;
  final String valueHint;
  final List<_KvEntryControllers> rows;
  final VoidCallback onAdd;
  final ValueChanged<int> onRemove;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    InputDecoration cellDecoration(String placeholder) => InputDecoration(
          isDense: true,
          filled: true,
          fillColor:
              c.isDark ? c.scaffold : c.scaffold.withValues(alpha: 0.72),
          hintText: placeholder,
          hintStyle: qingyaMonoStyle(
            size: 11.5,
            color: c.textTertiary.withValues(alpha: 0.7),
            tabular: false,
          ),
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
            borderSide: BorderSide(
              color: c.hairline.withValues(alpha: 0.85),
              width: 0.85,
            ),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
            borderSide: BorderSide(
              color: c.primary.withValues(alpha: 0.78),
              width: 1.25,
            ),
          ),
        );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: c.textSecondary,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                hint,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: c.textTertiary),
              ),
            ),
            _InlineGhostPill(
              label: '添加',
              icon: Icons.add_rounded,
              onTap: onAdd,
            ),
          ],
        ),
        if (rows.isNotEmpty) ...[
          const SizedBox(height: 8),
          for (var i = 0; i < rows.length; i++) ...[
            if (i > 0) const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  flex: 4,
                  child: TextField(
                    controller: rows[i].keyCtrl,
                    style: qingyaMonoStyle(
                      size: 12,
                      color: c.textPrimary,
                      tabular: false,
                    ),
                    decoration: cellDecoration(keyHint),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 6,
                  child: TextField(
                    controller: rows[i].valueCtrl,
                    style: qingyaMonoStyle(
                      size: 12,
                      color: c.textPrimary,
                      tabular: false,
                    ),
                    decoration: cellDecoration(valueHint),
                  ),
                ),
                const SizedBox(width: 4),
                IconButton(
                  tooltip: '移除',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  onPressed: () => onRemove(i),
                  icon: Icon(
                    Icons.close_rounded,
                    size: 15,
                    color: c.textTertiary,
                  ),
                ),
              ],
            ),
          ],
        ],
      ],
    );
  }
}

/// 轻盈单选胶囊组（取代笨重的原生下拉表单框）。
class _CleanOptionPills<T> extends StatelessWidget {
  const _CleanOptionPills({
    required this.label,
    required this.value,
    required this.options,
    required this.onChanged,
  });

  final String label;
  final T value;
  final List<(T, String)> options;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w500,
            color: c.textSecondary,
          ),
        ),
        const SizedBox(height: 7),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final (optVal, optLabel) in options)
              InkWell(
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
                onTap: () => onChanged(optVal),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 140),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6.5,
                  ),
                  decoration: BoxDecoration(
                    color: optVal == value
                        ? (c.isDark ? c.card : c.textPrimary)
                        : (c.isDark
                            ? c.scaffold
                            : c.surfaceSubtle.withValues(alpha: 0.85)),
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    border: Border.all(
                      color: optVal == value
                          ? (c.isDark ? c.primary.withValues(alpha: 0.65) : c.textPrimary)
                          : c.hairline.withValues(alpha: 0.6),
                      width: 0.85,
                    ),
                  ),
                  child: Text(
                    optLabel,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight:
                          optVal == value ? FontWeight.w600 : FontWeight.w500,
                      color: optVal == value
                          ? (c.isDark ? c.textPrimary : c.card)
                          : c.textSecondary,
                      height: 1.1,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

class _InlineGhostPill extends StatelessWidget {
  const _InlineGhostPill({
    required this.label,
    required this.onTap,
    this.icon,
    this.accent,
  });

  final String label;
  final VoidCallback onTap;
  final IconData? icon;
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final fg = accent ?? c.textPrimary;
    return Material(
      color: c.isDark
          ? c.card.withValues(alpha: 0.8)
          : c.card.withValues(alpha: 0.95),
      borderRadius: BorderRadius.circular(QingyaRadius.pill),
      child: InkWell(
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(QingyaRadius.pill),
            border: Border.all(
              color: (accent ?? c.hairline).withValues(alpha: 0.45),
              width: 0.75,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 13, color: fg),
                const SizedBox(width: 4),
              ],
              Text(
                label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: fg,
                  height: 1.1,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 桌面端逻辑项目编辑器。
Future<MCPProject?> showMcpProjectEditorSheet(
  BuildContext context, {
  MCPProject? initial,
}) {
  return showQingyaAdaptiveSheet<MCPProject>(
    context: context,
    desktopMaxWidth: 520,
    builder: (ctx) => _McpProjectEditor(initial: initial),
  );
}

class _McpProjectEditor extends StatefulWidget {
  const _McpProjectEditor({this.initial});

  final MCPProject? initial;

  @override
  State<_McpProjectEditor> createState() => _McpProjectEditorState();
}

class _McpProjectEditorState extends State<_McpProjectEditor> {
  late final _idCtrl = TextEditingController(text: widget.initial?.id ?? '');
  late final _nameCtrl = TextEditingController(text: widget.initial?.name ?? '');
  late final _descCtrl = TextEditingController(text: widget.initial?.description ?? '');
  late final _noteCtrl = TextEditingController(text: widget.initial?.note ?? '');
  late final _colorCtrl = TextEditingController(
    text: widget.initial?.color.isNotEmpty == true ? widget.initial!.color : '#159A6E',
  );
  late final _disabledCtrl = TextEditingController(
    text: (widget.initial?.disabledTools ?? const []).join(', '),
  );
  String? _error;

  @override
  void dispose() {
    _idCtrl.dispose();
    _nameCtrl.dispose();
    _descCtrl.dispose();
    _noteCtrl.dispose();
    _colorCtrl.dispose();
    _disabledCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final id = _idCtrl.text.trim().toLowerCase();
    if (!validMcpSlug(id)) {
      setState(() => _error = '项目 ID 需以小写字母或数字开头，仅支持 a-z、0-9、-、_');
      return;
    }
    if (_nameCtrl.text.trim().isEmpty) {
      setState(() => _error = '请填写项目名称');
      return;
    }
    Navigator.of(context).pop(
      MCPProject(
        id: id,
        name: _nameCtrl.text.trim(),
        description: _descCtrl.text.trim(),
        note: _noteCtrl.text.trim(),
        color: _colorCtrl.text.trim(),
        disabledTools: _disabledCtrl.text
            .split(',')
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList(),
        upstreams: widget.initial?.upstreams ?? const [],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final isNew = widget.initial == null;
    const presetColors = <String>[
      '#159A6E',
      '#1C6BA3',
      '#7A63D6',
      '#C96F4E',
      '#C47A1E',
      '#C95A85',
    ];
    final currentHex = _colorCtrl.text.trim().toUpperCase();
    return Material(
      type: MaterialType.transparency,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 12, 12),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        isNew ? '新建项目' : '编辑项目',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: c.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '把指定代码仓库的专属工具收口到同一分组',
                        style: TextStyle(fontSize: 12, color: c.textTertiary),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '关闭',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded, size: 19),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: c.divider),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _nameCtrl,
                          decoration: const InputDecoration(
                            labelText: '项目名称',
                            hintText: 'Qingya 轻芽',
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextField(
                          controller: _idCtrl,
                          enabled: isNew,
                          style: qingyaMonoStyle(
                            size: 13,
                            color: isNew ? c.textPrimary : c.textTertiary,
                            tabular: false,
                          ),
                          decoration: const InputDecoration(
                            labelText: '项目标识',
                            hintText: 'agent-status',
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _descCtrl,
                    decoration: const InputDecoration(
                      labelText: '项目描述（供路由识别匹配，可选）',
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _noteCtrl,
                    decoration: const InputDecoration(
                      labelText: '备注说明（仅界面展示，可选）',
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Text(
                        '标识色',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                          color: c.textSecondary,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final hex in presetColors)
                              InkWell(
                                borderRadius:
                                    BorderRadius.circular(QingyaRadius.pill),
                                onTap: () =>
                                    setState(() => _colorCtrl.text = hex),
                                child: Container(
                                  width: 24,
                                  height: 24,
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    color: parseMcpHexColor(hex),
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: currentHex == hex
                                          ? c.textPrimary
                                          : Colors.transparent,
                                      width: 2,
                                    ),
                                  ),
                                  child: currentHex == hex
                                      ? const Icon(
                                          Icons.check_rounded,
                                          size: 13,
                                          color: Colors.white,
                                        )
                                      : null,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _disabledCtrl,
                    decoration: const InputDecoration(
                      labelText: '该项目禁用的工具（逗号分隔，可选）',
                    ),
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      _error!,
                      style: TextStyle(fontSize: 12, color: c.confirm),
                    ),
                  ],
                ],
              ),
            ),
          ),
          Divider(height: 1, color: c.divider),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 14),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                McpSoftActionButton(
                  label: '取消',
                  compact: true,
                  onTap: () => Navigator.of(context).pop(),
                ),
                const SizedBox(width: 8),
                McpSoftActionButton(
                  label: '保存项目',
                  primary: true,
                  compact: true,
                  onTap: _submit,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 桌面端加密密钥新建/轮换弹层（只写明文，服务端立即 AES-256-GCM 加密存储，列表永不回显明文）。
Future<({String name, MCPSecretUpsertRequest req})?> showMcpSecretEditorSheet(
  BuildContext context, {
  MCPSecretMeta? existing,
  required List<MCPMachineOverviewItem> machines,
}) {
  return showQingyaAdaptiveSheet<({String name, MCPSecretUpsertRequest req})>(
    context: context,
    desktopMaxWidth: 500,
    builder: (ctx) => _McpSecretEditor(existing: existing, machines: machines),
  );
}

class _McpSecretEditor extends StatefulWidget {
  const _McpSecretEditor({this.existing, required this.machines});

  final MCPSecretMeta? existing;
  final List<MCPMachineOverviewItem> machines;

  @override
  State<_McpSecretEditor> createState() => _McpSecretEditorState();
}

class _McpSecretEditorState extends State<_McpSecretEditor> {
  late final _nameCtrl = TextEditingController(text: widget.existing?.name ?? '');
  late final _descCtrl = TextEditingController(text: widget.existing?.description ?? '');
  final _valueCtrl = TextEditingController();
  late String _scope = widget.existing?.scope ?? kMCPScopeGlobal;
  bool _obscure = true;
  String? _error;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _descCtrl.dispose();
    _valueCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _nameCtrl.text.trim();
    if (!RegExp(r'^[A-Za-z_][A-Za-z0-9_.-]{0,63}$').hasMatch(name)) {
      setState(() => _error = '密钥名需以字母或下划线开头，长度 1~64，仅含字母/数字/_.-');
      return;
    }
    if (_valueCtrl.text.trim().isEmpty) {
      setState(() => _error = '请输入新的密钥值');
      return;
    }
    Navigator.of(context).pop((
      name: name,
      req: MCPSecretUpsertRequest(
        scope: _scope,
        description: _descCtrl.text.trim(),
        value: _valueCtrl.text.trim(),
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final isNew = widget.existing == null;
    final scopeItems = <DropdownMenuItem<String>>[
      const DropdownMenuItem(value: kMCPScopeGlobal, child: Text('全局共享 (global)')),
      for (final m in widget.machines)
        DropdownMenuItem(
          value: 'machine:${m.machineId}',
          child: Text('仅限设备：${m.machineName}'),
        ),
    ];
    if (!scopeItems.any((e) => e.value == _scope)) {
      scopeItems.add(DropdownMenuItem(value: _scope, child: Text(_scope)));
    }
    return Material(
      type: MaterialType.transparency,
      child: SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            isNew ? '新建加密密钥' : '更新密钥值 · ${widget.existing!.name}',
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: c.textPrimary,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '密钥值将立即使用 AES-256-GCM 加密存储，保存后管理端仅展示脱敏提示，绝不回显明文。模板中可通过 \${secret:NAME} 引用。',
            style: TextStyle(fontSize: 12, color: c.textSecondary, height: 1.45),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _nameCtrl,
            enabled: isNew,
            decoration: const InputDecoration(
              labelText: '密钥名称',
              hintText: 'CONTEXT7_API_KEY',
            ),
          ),
          const SizedBox(height: 10),
          DropdownButtonFormField<String>(
            isExpanded: true,
            initialValue: _scope,
            decoration: const InputDecoration(labelText: '生效作用域'),
            items: scopeItems,
            onChanged: isNew ? (v) => setState(() => _scope = v ?? kMCPScopeGlobal) : null,
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _descCtrl,
            decoration: const InputDecoration(labelText: '用途说明（可选）'),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _valueCtrl,
            obscureText: _obscure,
            decoration: InputDecoration(
              labelText: isNew ? '密钥明文' : '新的密钥明文（覆盖旧值）',
              suffixIcon: IconButton(
                onPressed: () => setState(() => _obscure = !_obscure),
                icon: Icon(
                  _obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                  size: 18,
                ),
              ),
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(_error!, style: TextStyle(fontSize: 12, color: c.confirm)),
          ],
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('取消'),
              ),
              const SizedBox(width: 8),
              FilledButton(onPressed: _submit, child: const Text('加密保存')),
            ],
          ),
        ],
      ),
      ),
    );
  }
}

/// 桌面端新建入口令牌弹层。
Future<MCPEntryTokenUpsertRequest?> showMcpTokenEditorSheet(
  BuildContext context, {
  required List<MCPMachineOverviewItem> machines,
}) {
  return showQingyaAdaptiveSheet<MCPEntryTokenUpsertRequest>(
    context: context,
    desktopMaxWidth: 480,
    builder: (ctx) => _McpTokenEditor(machines: machines),
  );
}

class _McpTokenEditor extends StatefulWidget {
  const _McpTokenEditor({required this.machines});

  final List<MCPMachineOverviewItem> machines;

  @override
  State<_McpTokenEditor> createState() => _McpTokenEditorState();
}

class _McpTokenEditorState extends State<_McpTokenEditor> {
  final _nameCtrl = TextEditingController();
  String _clientKind = '';
  String _machineId = '';
  String? _error;

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    if (_nameCtrl.text.trim().isEmpty) {
      setState(() => _error = '请输入令牌名称');
      return;
    }
    Navigator.of(context).pop(
      MCPEntryTokenUpsertRequest(
        name: _nameCtrl.text.trim(),
        clientKind: _clientKind,
        machineId: _machineId,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Material(
      type: MaterialType.transparency,
      child: SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '新建网关入口令牌',
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: c.textPrimary,
            ),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _nameCtrl,
            decoration: const InputDecoration(
              labelText: '令牌名称',
              hintText: 'Claude Code 专用',
            ),
          ),
          const SizedBox(height: 10),
          DropdownButtonFormField<String>(
            isExpanded: true,
            initialValue: _clientKind,
            decoration: const InputDecoration(labelText: '绑定客户端类型（用于客户端级工具覆写）'),
            items: [
              const DropdownMenuItem(value: '', child: Text('不限制（通用）')),
              for (final id in kMCPPresetClientIds)
                DropdownMenuItem(value: id, child: Text(mcpClientDisplayName(id))),
            ],
            onChanged: (v) => setState(() => _clientKind = v ?? ''),
          ),
          const SizedBox(height: 10),
          DropdownButtonFormField<String>(
            isExpanded: true,
            initialValue: _machineId,
            decoration: const InputDecoration(labelText: '限定生效设备（可选）'),
            items: [
              const DropdownMenuItem(value: '', child: Text('全部设备通用')),
              for (final m in widget.machines)
                DropdownMenuItem(value: m.machineId, child: Text(m.machineName)),
            ],
            onChanged: (v) => setState(() => _machineId = v ?? ''),
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(_error!, style: TextStyle(fontSize: 12, color: c.confirm)),
          ],
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('取消'),
              ),
              const SizedBox(width: 8),
              FilledButton(onPressed: _submit, child: const Text('生成令牌')),
            ],
          ),
        ],
      ),
      ),
    );
  }
}

/// 一次性展示新生成/轮换/显式查看的入口令牌明文，带一键复制按钮。
Future<void> showMcpTokenOnceDialog(
  BuildContext context, {
  required MCPEntryToken token,
  String title = '入口令牌已生成',
}) {
  return showDialog<void>(
    context: context,
    builder: (ctx) {
      final c = ctx.qingya;
      return AlertDialog(
        title: Text(title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '请立即复制并妥善保存该令牌（列表页默认仅展示末四位脱敏后缀）：',
              style: TextStyle(fontSize: 12.5, color: c.textSecondary),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
                border: Border.all(color: c.hairline),
              ),
              child: SelectableText(
                token.token.isNotEmpty ? token.token : token.tokenSuffix,
                style: qingyaMonoStyle(
                  size: 12.5,
                  weight: FontWeight.w600,
                  color: c.textPrimary,
                  tabular: false,
                ),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
          FilledButton.icon(
            onPressed: () {
              copyMcpText(ctx, '入口令牌', token.token);
              Navigator.of(ctx).pop();
            },
            icon: const Icon(Icons.copy_rounded, size: 15),
            label: const Text('复制令牌'),
          ),
        ],
      );
    },
  );
}

/// 桌面端单机覆写配置编辑器（可远程编辑任意设备，包括无界面 Linux 服务器）。
Future<MCPDeviceOverride?> showMcpDeviceOverrideEditorSheet(
  BuildContext context, {
  required String machineName,
  required MCPDeviceOverride initial,
  required List<MCPProject> projects,
}) {
  return showQingyaAdaptiveSheet<MCPDeviceOverride>(
    context: context,
    desktopMaxWidth: 580,
    builder: (ctx) => _McpDeviceOverrideEditor(
      machineName: machineName,
      initial: initial,
      projects: projects,
    ),
  );
}

class _McpDeviceOverrideEditor extends StatefulWidget {
  const _McpDeviceOverrideEditor({
    required this.machineName,
    required this.initial,
    required this.projects,
  });

  final String machineName;
  final MCPDeviceOverride initial;
  final List<MCPProject> projects;

  @override
  State<_McpDeviceOverrideEditor> createState() =>
      _McpDeviceOverrideEditorState();
}

class _McpDeviceOverrideEditorState extends State<_McpDeviceOverrideEditor> {
  late String _host = widget.initial.listenHost.isEmpty
      ? kMCPDefaultListenHost
      : widget.initial.listenHost;
  late final _portCtrl = TextEditingController(
    text: widget.initial.listenPort?.toString() ?? '',
  );
  late final _keyCtrl = TextEditingController(text: widget.initial.serverKey);
  late final _rootsCtrl = TextEditingController(
    text: formatKeyValueLines(widget.initial.projectRoots),
  );
  String? _error;

  @override
  void dispose() {
    _portCtrl.dispose();
    _keyCtrl.dispose();
    _rootsCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final portText = _portCtrl.text.trim();
    int? port;
    if (portText.isNotEmpty) {
      port = int.tryParse(portText);
      if (port == null || port < 1024 || port > 65535) {
        setState(() => _error = '端口覆写需在 1024 ~ 65535 之间，或留空继承全局默认');
        return;
      }
    }
    Navigator.of(context).pop(
      widget.initial.copyWith(
        listenHost: _host,
        listenPort: port,
        clearListenPort: portText.isEmpty,
        serverKey: _keyCtrl.text.trim(),
        projectRoots: parseKeyValueLines(_rootsCtrl.text),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final projectHints = widget.projects.map((p) => '${p.id}=/path/to/${p.id}').join('\n');
    return Material(
      type: MaterialType.transparency,
      child: SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '编辑单机覆写 · ${widget.machineName}',
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: c.textPrimary,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '保存后自动通过中心服务下发至该设备（含无界面 Linux 服务器），网关仅绑定本机回环地址。',
            style: TextStyle(fontSize: 12, color: c.textSecondary),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: DropdownButtonFormField<String>(
                  isExpanded: true,
                  initialValue: _host == '::1' ? '::1' : '127.0.0.1',
                  decoration: const InputDecoration(labelText: '监听回环地址'),
                  items: const [
                    DropdownMenuItem(value: '127.0.0.1', child: Text('127.0.0.1 (IPv4)')),
                    DropdownMenuItem(value: '::1', child: Text('::1 (IPv6)')),
                  ],
                  onChanged: (v) {
                    if (v != null) setState(() => _host = v);
                  },
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  controller: _portCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '监听端口覆写（可选）',
                    hintText: '留空继承默认 18790',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _keyCtrl,
            decoration: const InputDecoration(
              labelText: '客户端服务键名覆写（可选）',
              hintText: '留空继承全局默认 qingya',
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _rootsCtrl,
            maxLines: 5,
            style: qingyaMonoStyle(size: 12, color: c.textPrimary),
            decoration: InputDecoration(
              labelText: '本机项目工作区路径映射（每行 project_id=本机绝对路径）',
              hintText: projectHints.isEmpty ? 'agent-status=/home/user/agent-status' : projectHints,
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(_error!, style: TextStyle(fontSize: 12, color: c.confirm)),
          ],
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('取消'),
              ),
              const SizedBox(width: 8),
              FilledButton(onPressed: _submit, child: const Text('保存单机覆写')),
            ],
          ),
        ],
      ),
      ),
    );
  }
}

/// 桌面端单机对指定全局/项目模板的字段级覆写编辑器（command / args / cwd / url / env / headers / 启用态）。
Future<({String serviceId, MCPUpstreamOverride? override})?>
    showMcpUpstreamOverrideEditorSheet(
  BuildContext context, {
  required String machineName,
  required List<MCPUpstreamTemplate> baseTemplates,
  required Map<String, MCPUpstreamOverride> existingOverrides,
  String? initialServiceId,
}) {
  return showQingyaAdaptiveSheet<
      ({String serviceId, MCPUpstreamOverride? override})>(
    context: context,
    desktopMaxWidth: 580,
    builder: (ctx) => _McpUpstreamOverrideEditor(
      machineName: machineName,
      baseTemplates: baseTemplates,
      existingOverrides: existingOverrides,
      initialServiceId: initialServiceId,
    ),
  );
}

class _McpUpstreamOverrideEditor extends StatefulWidget {
  const _McpUpstreamOverrideEditor({
    required this.machineName,
    required this.baseTemplates,
    required this.existingOverrides,
    this.initialServiceId,
  });

  final String machineName;
  final List<MCPUpstreamTemplate> baseTemplates;
  final Map<String, MCPUpstreamOverride> existingOverrides;
  final String? initialServiceId;

  @override
  State<_McpUpstreamOverrideEditor> createState() =>
      _McpUpstreamOverrideEditorState();
}

class _McpUpstreamOverrideEditorState
    extends State<_McpUpstreamOverrideEditor> {
  late String _serviceId;
  bool? _enabledOverride;
  final _cmdCtrl = TextEditingController();
  final _argsCtrl = TextEditingController();
  final _cwdCtrl = TextEditingController();
  final _urlCtrl = TextEditingController();
  final _envCtrl = TextEditingController();
  final _headersCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _serviceId = widget.initialServiceId ??
        (widget.baseTemplates.isNotEmpty
            ? widget.baseTemplates.first.serviceId
            : '');
    _loadForService(_serviceId);
  }

  void _loadForService(String sid) {
    final ov = widget.existingOverrides[sid];
    _enabledOverride = ov?.enabled;
    _cmdCtrl.text = ov?.command ?? '';
    _argsCtrl.text = ov?.args?.join(' ') ?? '';
    _cwdCtrl.text = ov?.cwd ?? '';
    _urlCtrl.text = ov?.url ?? '';
    _envCtrl.text = formatKeyValueLines(ov?.env ?? const {});
    _headersCtrl.text = formatKeyValueLines(ov?.headers ?? const {});
  }

  @override
  void dispose() {
    _cmdCtrl.dispose();
    _argsCtrl.dispose();
    _cwdCtrl.dispose();
    _urlCtrl.dispose();
    _envCtrl.dispose();
    _headersCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    if (_serviceId.isEmpty) return;
    final cmd = _cmdCtrl.text.trim();
    final argsRaw = _argsCtrl.text.trim();
    final cwd = _cwdCtrl.text.trim();
    final url = _urlCtrl.text.trim();
    final env = parseKeyValueLines(_envCtrl.text);
    final headers = parseKeyValueLines(_headersCtrl.text);
    final prev = widget.existingOverrides[_serviceId];
    final next = MCPUpstreamOverride(
      enabled: _enabledOverride,
      command: cmd.isNotEmpty ? cmd : null,
      args: argsRaw.isNotEmpty
          ? argsRaw.split(RegExp(r'\s+')).where((e) => e.isNotEmpty).toList()
          : null,
      cwd: cwd.isNotEmpty ? cwd : null,
      url: url.isNotEmpty ? url : null,
      env: env,
      unsetEnv: prev?.unsetEnv ?? const [],
      headers: headers,
      unsetHeaders: prev?.unsetHeaders ?? const [],
      managedCommand: prev?.managedCommand,
      managedArgs: prev?.managedArgs,
      managedCwd: prev?.managedCwd,
      managedEnv: prev?.managedEnv ?? const {},
      managedReadyUrl: prev?.managedReadyUrl,
    );
    Navigator.of(context).pop((
      serviceId: _serviceId,
      override: next.isEmpty ? null : next,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final items = [
      for (final u in widget.baseTemplates)
        DropdownMenuItem(
          value: u.serviceId,
          child: Text('${u.displayTitle} (${u.serviceId})'),
        ),
    ];
    return Material(
      type: MaterialType.transparency,
      child: SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '单机模板字段覆写 · ${widget.machineName}',
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: c.textPrimary,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '留空字段将继承全局/项目模板默认值；仅填写需在 ${widget.machineName} 上差异化调整的路径、命令或环境变量。',
            style: TextStyle(fontSize: 12, color: c.textSecondary),
          ),
          const SizedBox(height: 14),
          if (items.isNotEmpty)
            DropdownButtonFormField<String>(
              isExpanded: true,
              initialValue:
                  items.any((e) => e.value == _serviceId) ? _serviceId : items.first.value,
              decoration: const InputDecoration(labelText: '目标模板服务'),
              items: items,
              onChanged: (v) {
                if (v == null) return;
                setState(() {
                  _serviceId = v;
                  _loadForService(v);
                });
              },
            ),
          const SizedBox(height: 10),
          DropdownButtonFormField<String>(
            isExpanded: true,
            initialValue: _enabledOverride == null
                ? 'inherit'
                : (_enabledOverride! ? 'on' : 'off'),
            decoration: const InputDecoration(labelText: '本机启停状态'),
            items: const [
              DropdownMenuItem(value: 'inherit', child: Text('继承模板设置')),
              DropdownMenuItem(value: 'on', child: Text('在本机强制启用')),
              DropdownMenuItem(value: 'off', child: Text('在本机禁用')),
            ],
            onChanged: (v) => setState(() {
              _enabledOverride = v == 'on' ? true : (v == 'off' ? false : null);
            }),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _cmdCtrl,
            decoration: const InputDecoration(labelText: '启动命令覆写（可选）'),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _argsCtrl,
            decoration: const InputDecoration(labelText: '启动参数覆写（空格分隔，可选）'),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _cwdCtrl,
            decoration: const InputDecoration(labelText: '工作目录覆写（可选）'),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _urlCtrl,
            decoration: const InputDecoration(labelText: '端点 URL 覆写（可选）'),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _envCtrl,
            maxLines: 3,
            style: qingyaMonoStyle(size: 12, color: c.textPrimary),
            decoration: const InputDecoration(
              labelText: '额外/覆盖环境变量（KEY=VALUE，支持 \${secret:NAME}）',
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _headersCtrl,
            maxLines: 2,
            style: qingyaMonoStyle(size: 12, color: c.textPrimary),
            decoration: const InputDecoration(
              labelText: '额外/覆盖请求头（KEY=VALUE）',
            ),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              if (widget.existingOverrides.containsKey(_serviceId))
                TextButton(
                  onPressed: () => Navigator.of(context).pop((
                    serviceId: _serviceId,
                    override: null,
                  )),
                  child: Text('清除此项覆写', style: TextStyle(color: c.confirm)),
                ),
              const Spacer(),
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('取消'),
              ),
              const SizedBox(width: 8),
              FilledButton(onPressed: _submit, child: const Text('保存字段覆写')),
            ],
          ),
        ],
      ),
      ),
    );
  }
}

/// 单个上游服务脱敏运行日志查看与清空弹层。
Future<void> showMcpServiceLogsSheet(
  BuildContext context,
  WidgetRef ref, {
  required String machineId,
  required String serviceId,
}) {
  return showQingyaAdaptiveSheet<void>(
    context: context,
    desktopMaxWidth: 680,
    mobileHeightFactor: 0.85,
    expandMobileHeight: true,
    builder: (ctx) => _McpServiceLogsBody(
      machineId: machineId,
      serviceId: serviceId,
    ),
  );
}

class _McpServiceLogsBody extends ConsumerStatefulWidget {
  const _McpServiceLogsBody({
    required this.machineId,
    required this.serviceId,
  });

  final String machineId;
  final String serviceId;

  @override
  ConsumerState<_McpServiceLogsBody> createState() =>
      _McpServiceLogsBodyState();
}

class _McpServiceLogsBodyState extends ConsumerState<_McpServiceLogsBody> {
  MCPServiceLogsResult? _logs;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_load());
    });
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final res = await ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .getServiceLogs(widget.machineId, widget.serviceId);
      if (!mounted) return;
      setState(() {
        _logs = res;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  Future<void> _clear() async {
    try {
      await ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .clearServiceLogs(widget.machineId, widget.serviceId);
      await _load();
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '清空日志失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 14, 12, 10),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '服务运行日志（已脱敏）',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                    Text(
                      widget.serviceId,
                      style: qingyaMonoStyle(size: 11.5, color: c.textTertiary),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: '刷新',
                onPressed: _load,
                icon: const Icon(Icons.refresh_rounded, size: 18),
              ),
              IconButton(
                tooltip: '清空日志',
                onPressed: _clear,
                icon: const Icon(Icons.delete_sweep_outlined, size: 18),
              ),
              IconButton(
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close_rounded, size: 18),
              ),
            ],
          ),
        ),
        Divider(height: 1, color: c.divider),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
              : _error != null
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(20),
                        child: Text(_error!, style: TextStyle(color: c.confirm)),
                      ),
                    )
                  : (_logs == null || _logs!.entries.isEmpty)
                      ? Center(
                          child: Text(
                            '暂无运行日志',
                            style: TextStyle(color: c.textTertiary),
                          ),
                        )
                      : ListView.separated(
                          padding: const EdgeInsets.all(16),
                          itemCount: _logs!.entries.length,
                          separatorBuilder: (_, __) => const SizedBox(height: 6),
                          itemBuilder: (_, i) {
                            final e = _logs!.entries[i];
                            final streamColor = switch (e.stream) {
                              'stderr' => c.confirm,
                              'lifecycle' => c.primary,
                              _ => c.textSecondary,
                            };
                            return SelectableText.rich(
                              TextSpan(
                                children: [
                                  TextSpan(
                                    text: '${formatClockTimeWithSeconds(e.timestamp)} ',
                                    style: qingyaMonoStyle(
                                      size: 11,
                                      color: c.textTertiary,
                                    ),
                                  ),
                                  TextSpan(
                                    text: '[${e.stream}] ',
                                    style: qingyaMonoStyle(
                                      size: 11,
                                      weight: FontWeight.w600,
                                      color: streamColor,
                                    ),
                                  ),
                                  TextSpan(
                                    text: e.line,
                                    style: qingyaMonoStyle(
                                      size: 11.5,
                                      color: c.textPrimary,
                                      tabular: false,
                                    ),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
        ),
      ],
    );
  }
}
