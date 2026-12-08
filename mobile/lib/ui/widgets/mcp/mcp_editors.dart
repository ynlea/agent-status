import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../domain/formatters.dart';
import '../../../domain/mcp_models.dart';
import '../../../theme/qingya_theme.dart';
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
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: const Text('新接入设备默认启用本地网关', style: TextStyle(fontSize: 13.5)),
            value: _defaultEnabled,
            onChanged: (v) => setState(() => _defaultEnabled = v),
          ),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: const Text('前缀缓存保护（冻结活跃会话工具列表）', style: TextStyle(fontSize: 13.5)),
            subtitle: const Text(
              '开启后配置变更不打断进行中的提示词缓存，需手动同步才通知客户端',
              style: TextStyle(fontSize: 11.5),
            ),
            value: _freezeTools,
            onChanged: (v) => setState(() => _freezeTools = v),
          ),
          SwitchListTile.adaptive(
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

/// 桌面端上游服务模板编辑器（支持全局模板、项目模板与单机本地服务，含无 Docker 本地托管进程配置）。
Future<MCPUpstreamTemplate?> showMcpUpstreamEditorSheet(
  BuildContext context, {
  MCPUpstreamTemplate? initial,
  String scope = kMCPScopeGlobal,
  String sheetTitle = '编辑上游服务模板',
}) {
  return showQingyaAdaptiveSheet<MCPUpstreamTemplate>(
    context: context,
    desktopMaxWidth: 620,
    builder: (ctx) => _McpUpstreamEditor(
      initial: initial,
      scope: scope,
      sheetTitle: sheetTitle,
    ),
  );
}

class _McpUpstreamEditor extends StatefulWidget {
  const _McpUpstreamEditor({
    this.initial,
    required this.scope,
    required this.sheetTitle,
  });

  final MCPUpstreamTemplate? initial;
  final String scope;
  final String sheetTitle;

  @override
  State<_McpUpstreamEditor> createState() => _McpUpstreamEditorState();
}

class _McpUpstreamEditorState extends State<_McpUpstreamEditor> {
  late final _idCtrl = TextEditingController(text: widget.initial?.id ?? '');
  late final _titleCtrl = TextEditingController(text: widget.initial?.title ?? '');
  late final _descCtrl = TextEditingController(text: widget.initial?.description ?? '');
  late String _transport = widget.initial?.transport ?? kMCPTransportStreamableHTTP;
  late String _shareScope = widget.initial?.shareScope ?? '';
  late String _sleepPolicy = widget.initial?.sleepPolicy ?? kMCPSleepPolicyOnDemand;
  late bool _enabled = widget.initial?.enabled ?? true;
  late final _urlCtrl = TextEditingController(text: widget.initial?.url ?? '');
  late final _cmdCtrl = TextEditingController(text: widget.initial?.command ?? '');
  late final _argsCtrl = TextEditingController(
    text: (widget.initial?.args ?? const []).join(' '),
  );
  late final _cwdCtrl = TextEditingController(text: widget.initial?.cwd ?? '');
  late final _envCtrl = TextEditingController(
    text: formatKeyValueLines(widget.initial?.env ?? const {}),
  );
  late final _headersCtrl = TextEditingController(
    text: formatKeyValueLines(widget.initial?.headers ?? const {}),
  );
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

  String? _error;

  @override
  void dispose() {
    _idCtrl.dispose();
    _titleCtrl.dispose();
    _descCtrl.dispose();
    _urlCtrl.dispose();
    _cmdCtrl.dispose();
    _argsCtrl.dispose();
    _cwdCtrl.dispose();
    _envCtrl.dispose();
    _headersCtrl.dispose();
    _allowCtrl.dispose();
    _denyCtrl.dispose();
    _agentsCtrl.dispose();
    _idleSleepCtrl.dispose();
    _managedCmdCtrl.dispose();
    _managedArgsCtrl.dispose();
    _managedCwdCtrl.dispose();
    _managedReadyCtrl.dispose();
    super.dispose();
  }

  List<String> _splitCsv(String raw) => raw
      .split(',')
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();

  List<String> _splitArgs(String raw) => raw
      .trim()
      .split(RegExp(r'\s+'))
      .where((e) => e.isNotEmpty)
      .toList();

  void _submit() {
    final id = _idCtrl.text.trim().toLowerCase();
    if (!validMcpSlug(id)) {
      setState(() => _error = '服务标识需以小写字母或数字开头，仅支持 a-z、0-9、-、_');
      return;
    }
    if (_transport == kMCPTransportStdio && _cmdCtrl.text.trim().isEmpty) {
      setState(() => _error = 'stdio 传输必须填写启动命令');
      return;
    }
    if (_transport != kMCPTransportStdio && _urlCtrl.text.trim().isEmpty) {
      setState(() => _error = 'HTTP / SSE 传输必须填写服务端点 URL');
      return;
    }
    if (_managedEnabled && _managedCmdCtrl.text.trim().isEmpty) {
      setState(() => _error = '已启用本地托管进程，请填写托管进程启动命令');
      return;
    }
    final idleSec = int.tryParse(_idleSleepCtrl.text.trim());
    final existingManaged = widget.initial?.managed;
    Navigator.of(context).pop(
      MCPUpstreamTemplate(
        id: id,
        scope: widget.scope,
        title: _titleCtrl.text.trim(),
        description: _descCtrl.text.trim(),
        icon: widget.initial?.icon ?? '',
        transport: _transport,
        command: _cmdCtrl.text.trim(),
        args: _splitArgs(_argsCtrl.text),
        cwd: _cwdCtrl.text.trim(),
        env: parseKeyValueLines(_envCtrl.text),
        url: _urlCtrl.text.trim(),
        headers: parseKeyValueLines(_headersCtrl.text),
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
    final isStdio = _transport == kMCPTransportStdio;

    return Material(
      type: MaterialType.transparency,
      child: SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            widget.sheetTitle,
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
                  controller: _idCtrl,
                  enabled: isNew,
                  decoration: const InputDecoration(
                    labelText: '服务标识 (slug)',
                    hintText: 'context7',
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  controller: _titleCtrl,
                  decoration: const InputDecoration(
                    labelText: '展示名称',
                    hintText: 'Context7 文档库',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _descCtrl,
            decoration: const InputDecoration(labelText: '简介说明（可选）'),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: DropdownButtonFormField<String>(
                  isExpanded: true,
                  initialValue: _transport,
                  decoration: const InputDecoration(labelText: '传输协议'),
                  items: const [
                    DropdownMenuItem(
                      value: kMCPTransportStreamableHTTP,
                      child: Text('Streamable HTTP'),
                    ),
                    DropdownMenuItem(value: kMCPTransportSSE, child: Text('SSE')),
                    DropdownMenuItem(value: kMCPTransportStdio, child: Text('stdio 本地进程')),
                  ],
                  onChanged: (v) {
                    if (v != null) setState(() => _transport = v);
                  },
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: DropdownButtonFormField<String>(
                  isExpanded: true,
                  initialValue: _shareScope,
                  decoration: const InputDecoration(labelText: '实例复用粒度'),
                  items: const [
                    DropdownMenuItem(value: '', child: Text('自动默认')),
                    DropdownMenuItem(value: kMCPShareScopeGlobal, child: Text('全局复用')),
                    DropdownMenuItem(value: kMCPShareScopeProject, child: Text('按项目复用')),
                    DropdownMenuItem(value: kMCPShareScopeSession, child: Text('按会话隔离')),
                  ],
                  onChanged: (v) => setState(() => _shareScope = v ?? ''),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (isStdio) ...[
            TextField(
              controller: _cmdCtrl,
              decoration: const InputDecoration(
                labelText: '启动命令',
                hintText: 'npx / uvx / python3 / 二进制路径',
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _argsCtrl,
              decoration: const InputDecoration(
                labelText: '命令行参数（空格分隔）',
                hintText: '-y @modelcontextprotocol/server-filesystem \${PROJECT_ROOT}',
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _cwdCtrl,
              decoration: const InputDecoration(
                labelText: '工作目录（可选，支持 \${PROJECT_ROOT}）',
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _envCtrl,
              maxLines: 3,
              style: qingyaMonoStyle(size: 12, color: c.textPrimary),
              decoration: const InputDecoration(
                labelText: '环境变量（每行 KEY=VALUE，支持 \${secret:NAME}）',
                hintText: 'API_KEY=\${secret:MY_KEY}',
              ),
            ),
          ] else ...[
            TextField(
              controller: _urlCtrl,
              decoration: const InputDecoration(
                labelText: '端点 URL',
                hintText: 'https://mcp.example.com/mcp',
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _headersCtrl,
              maxLines: 3,
              style: qingyaMonoStyle(size: 12, color: c.textPrimary),
              decoration: const InputDecoration(
                labelText: '请求头（每行 KEY=VALUE，支持 \${secret:NAME}）',
                hintText: 'Authorization=Bearer \${secret:CONTEXT7_API_KEY}',
              ),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: DropdownButtonFormField<String>(
                  isExpanded: true,
                  initialValue: _sleepPolicy.isEmpty
                      ? kMCPSleepPolicyOnDemand
                      : _sleepPolicy,
                  decoration: const InputDecoration(labelText: '休眠策略'),
                  items: const [
                    DropdownMenuItem(value: kMCPSleepPolicyOnDemand, child: Text('按需唤醒')),
                    DropdownMenuItem(value: kMCPSleepPolicyAlwaysOn, child: Text('常驻运行')),
                    DropdownMenuItem(value: kMCPSleepPolicyManual, child: Text('手动启停')),
                  ],
                  onChanged: (v) {
                    if (v != null) setState(() => _sleepPolicy = v);
                  },
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  controller: _idleSleepCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '空闲休眠秒数',
                    hintText: '默认 600，0 关闭',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: const Text('启用本机托管子进程（binary / python / node / script）', style: TextStyle(fontSize: 13)),
            subtitle: const Text('支持按需拉起、健康探测、RSS 内存采集与一键休眠（不含 Docker）', style: TextStyle(fontSize: 11.5)),
            value: _managedEnabled,
            onChanged: (v) => setState(() => _managedEnabled = v),
          ),
          if (_managedEnabled) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: DropdownButtonFormField<String>(
                    isExpanded: true,
                    initialValue: _managedRuntime,
                    decoration: const InputDecoration(labelText: '托管运行时'),
                    items: const [
                      DropdownMenuItem(value: kMCPManagedRuntimeBinary, child: Text('binary 二进制')),
                      DropdownMenuItem(value: kMCPManagedRuntimePython, child: Text('python')),
                      DropdownMenuItem(value: kMCPManagedRuntimeNode, child: Text('node')),
                      DropdownMenuItem(value: kMCPManagedRuntimeScript, child: Text('script 脚本')),
                    ],
                    onChanged: (v) {
                      if (v != null) setState(() => _managedRuntime = v);
                    },
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    controller: _managedCmdCtrl,
                    decoration: const InputDecoration(
                      labelText: '托管启动命令',
                      hintText: 'python3',
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _managedArgsCtrl,
              decoration: const InputDecoration(labelText: '托管进程参数（空格分隔）'),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _managedCwdCtrl,
                    decoration: const InputDecoration(labelText: '托管工作目录'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    controller: _managedReadyCtrl,
                    decoration: const InputDecoration(
                      labelText: '就绪探测 URL',
                      hintText: 'http://127.0.0.1:19801/health',
                    ),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _allowCtrl,
                  decoration: const InputDecoration(
                    labelText: '工具白名单（逗号分隔）',
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  controller: _denyCtrl,
                  decoration: const InputDecoration(
                    labelText: '工具黑名单（逗号分隔）',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _agentsCtrl,
            decoration: const InputDecoration(
              labelText: '可见客户端限制（逗号分隔，空表示全部可见）',
              hintText: 'claude-code, codex',
            ),
          ),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: const Text('启用此服务', style: TextStyle(fontSize: 13.5)),
            value: _enabled,
            onChanged: (v) => setState(() => _enabled = v),
          ),
          if (_error != null) ...[
            const SizedBox(height: 6),
            Text(_error!, style: TextStyle(fontSize: 12, color: c.confirm)),
          ],
          const SizedBox(height: 14),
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
                child: const Text('保存服务'),
              ),
            ],
          ),
        ],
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
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            isNew ? '新建逻辑项目' : '编辑逻辑项目',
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
                  controller: _idCtrl,
                  enabled: isNew,
                  decoration: const InputDecoration(
                    labelText: '项目标识 (slug)',
                    hintText: 'agent-status',
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  controller: _nameCtrl,
                  decoration: const InputDecoration(
                    labelText: '项目名称',
                    hintText: 'Qingya 轻芽',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _descCtrl,
            decoration: const InputDecoration(
              labelText: '项目描述（暴露在自动路由索引中）',
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _noteCtrl,
                  decoration: const InputDecoration(
                    labelText: '界面备注（不进入 MCP 协议）',
                  ),
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 120,
                child: TextField(
                  controller: _colorCtrl,
                  decoration: const InputDecoration(labelText: '主题色 #hex'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _disabledCtrl,
            decoration: const InputDecoration(
              labelText: '该项目禁用的工具（逗号分隔）',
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
              FilledButton(onPressed: _submit, child: const Text('保存项目')),
            ],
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
    return SingleChildScrollView(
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
    return SingleChildScrollView(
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
    return SingleChildScrollView(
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
