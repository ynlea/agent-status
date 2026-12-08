import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../domain/formatters.dart';
import '../../../domain/mcp_agent_rules.dart';
import '../../../domain/mcp_models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/glass_surface.dart';
import 'mcp_common_widgets.dart';

/// 桌面端客户端差异预览与一键原子接入弹窗（默认键名 `qingya` 可自定义，写入前自动备份快照）。
Future<bool?> showMcpClientPreviewApplyDialog(
  BuildContext context,
  WidgetRef ref, {
  required String machineId,
  required MCPClientSetupStatus clientStatus,
  required List<MCPEntryToken> tokens,
  required String defaultServerKey,
}) {
  return showQingyaAdaptiveSheet<bool>(
    context: context,
    desktopMaxWidth: 740,
    builder: (ctx) => _McpClientPreviewApplyBody(
      machineId: machineId,
      clientStatus: clientStatus,
      tokens: tokens,
      defaultServerKey: defaultServerKey,
    ),
  );
}

class _McpClientPreviewApplyBody extends ConsumerStatefulWidget {
  const _McpClientPreviewApplyBody({
    required this.machineId,
    required this.clientStatus,
    required this.tokens,
    required this.defaultServerKey,
  });

  final String machineId;
  final MCPClientSetupStatus clientStatus;
  final List<MCPEntryToken> tokens;
  final String defaultServerKey;

  @override
  ConsumerState<_McpClientPreviewApplyBody> createState() =>
      _McpClientPreviewApplyBodyState();
}

class _McpClientPreviewApplyBodyState
    extends ConsumerState<_McpClientPreviewApplyBody> {
  late final TextEditingController _serverKeyCtrl = TextEditingController(
    text: widget.clientStatus.serverKey.isNotEmpty
        ? widget.clientStatus.serverKey
        : (widget.defaultServerKey.isNotEmpty
            ? widget.defaultServerKey
            : kMCPDefaultServerKey),
  );
  late String _targetPath = widget.clientStatus.defaultPath;
  String _tokenId = '';
  bool _archiveOld = false;
  bool _loading = true;
  bool _applying = false;
  MCPClientPreviewResult? _preview;
  String? _error;

  @override
  void initState() {
    super.initState();
    for (final t in widget.tokens) {
      if (t.clientKind == widget.clientStatus.client) {
        _tokenId = t.id;
        break;
      }
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_loadPreview());
    });
  }

  @override
  void dispose() {
    _serverKeyCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadPreview() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final res =
          await ref.read(mcpGatewayRepositoryProvider.notifier).previewClient(
                machineId: widget.machineId,
                clientId: widget.clientStatus.client,
                targetPath: _targetPath,
                serverKey: _serverKeyCtrl.text.trim(),
                tokenId: _tokenId,
                archiveOldMcps: _archiveOld,
              );
      if (!mounted) return;
      setState(() {
        _preview = res;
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

  Future<void> _apply() async {
    setState(() {
      _applying = true;
      _error = null;
    });
    try {
      final res =
          await ref.read(mcpGatewayRepositoryProvider.notifier).applyClient(
                machineId: widget.machineId,
                clientId: widget.clientStatus.client,
                targetPath: _targetPath,
                serverKey: _serverKeyCtrl.text.trim(),
                tokenId: _tokenId,
                archiveOldMcps: _archiveOld,
              );
      if (!mounted) return;
      if (res != null && res.ok) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '已为 ${widget.clientStatus.title} 写入网关配置（键名 ${res.serverKey}，已生成回滚快照）',
            ),
          ),
        );
        Navigator.of(context).pop(true);
      } else {
        setState(() {
          _applying = false;
          _error = '写入未返回成功状态';
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _applying = false;
        _error = '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final paths = <String>{
      if (widget.clientStatus.defaultPath.isNotEmpty)
        widget.clientStatus.defaultPath,
      ...widget.clientStatus.candidatePaths,
    }.toList();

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
                      '差异预览与一键接入 · ${widget.clientStatus.title}',
                      style: TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                    Text(
                      '格式 ${widget.clientStatus.format.toUpperCase()} · 写入前自动生成可回滚快照',
                      style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                    ),
                  ],
                ),
              ),
              IconButton(
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close_rounded, size: 19),
              ),
            ],
          ),
        ),
        Divider(height: 1, color: c.divider),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _serverKeyCtrl,
                        decoration: const InputDecoration(
                          labelText: '网关服务键名（默认 qingya）',
                          hintText: 'qingya',
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: DropdownButtonFormField<String>(
                        isExpanded: true,
                        initialValue: _tokenId,
                        decoration: const InputDecoration(labelText: '绑定入口令牌'),
                        items: [
                          const DropdownMenuItem(value: '', child: Text('默认令牌')),
                          for (final t in widget.tokens)
                            DropdownMenuItem(
                              value: t.id,
                              child: Text('${t.name} (${t.tokenSuffix})'),
                            ),
                        ],
                        onChanged: (v) {
                          setState(() => _tokenId = v ?? '');
                          unawaited(_loadPreview());
                        },
                      ),
                    ),
                  ],
                ),
                if (paths.length > 1) ...[
                  const SizedBox(height: 10),
                  DropdownButtonFormField<String>(
                    isExpanded: true,
                    initialValue: paths.contains(_targetPath) ? _targetPath : paths.first,
                    decoration: const InputDecoration(labelText: '目标配置文件路径'),
                    items: [
                      for (final p in paths)
                        DropdownMenuItem(value: p, child: Text(p)),
                    ],
                    onChanged: (v) {
                      if (v == null) return;
                      setState(() => _targetPath = v);
                      unawaited(_loadPreview());
                    },
                  ),
                ],
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text(
                          '归档客户端内原有直连 MCP 配置（写入快照可随时恢复）',
                          style: TextStyle(fontSize: 12.5),
                        ),
                        value: _archiveOld,
                        onChanged: (v) {
                          setState(() => _archiveOld = v);
                          unawaited(_loadPreview());
                        },
                      ),
                    ),
                    TextButton.icon(
                      onPressed: _loading ? null : _loadPreview,
                      icon: const Icon(Icons.refresh_rounded, size: 15),
                      label: const Text('刷新预览'),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                if (_loading)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 32),
                    child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
                  )
                else if (_error != null)
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: c.confirmSoft,
                      borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    ),
                    child: Text(_error!, style: TextStyle(color: c.confirm)),
                  )
                else if (_preview != null) ...[
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: c.surfaceSubtle,
                      borderRadius: BorderRadius.circular(QingyaRadius.sm),
                      border: Border.all(color: c.hairline),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                _preview!.targetPath,
                                style: qingyaMonoStyle(
                                  size: 11.5,
                                  color: c.textSecondary,
                                  tabular: false,
                                ),
                              ),
                            ),
                            if (_preview!.upToDate)
                              McpTagPill(
                                label: '已是最新',
                                color: c.done,
                                background: c.doneSoft,
                              ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Text(
                          '差异预览 (Diff)',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: c.textTertiary,
                          ),
                        ),
                        const SizedBox(height: 6),
                        SelectableText(
                          _preview!.diffText.isNotEmpty
                              ? _preview!.diffText
                              : _preview!.proposedContent,
                          style: qingyaMonoStyle(
                            size: 11.5,
                            color: c.textPrimary,
                            height: 1.5,
                            tabular: false,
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
        Divider(height: 1, color: c.divider),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 14),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('取消'),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: (_loading || _applying) ? null : _apply,
                icon: _applying
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.check_rounded, size: 16),
                label: Text(_applying ? '写入中…' : '确认原子写入'),
              ),
            ],
          ),
        ),
      ],
      ),
    );
  }
}

/// 客户端配置快照历史与安全回滚弹层。
Future<void> showMcpSnapshotsSheet(
  BuildContext context,
  WidgetRef ref, {
  required String machineId,
  required String machineName,
}) {
  return showQingyaAdaptiveSheet<void>(
    context: context,
    desktopMaxWidth: 700,
    mobileHeightFactor: 0.88,
    expandMobileHeight: true,
    builder: (ctx) => _McpSnapshotsBody(
      machineId: machineId,
      machineName: machineName,
    ),
  );
}

class _McpSnapshotsBody extends ConsumerStatefulWidget {
  const _McpSnapshotsBody({
    required this.machineId,
    required this.machineName,
  });

  final String machineId;
  final String machineName;

  @override
  ConsumerState<_McpSnapshotsBody> createState() => _McpSnapshotsBodyState();
}

class _McpSnapshotsBodyState extends ConsumerState<_McpSnapshotsBody> {
  List<MCPClientSnapshot> _items = const [];
  MCPClientSnapshotContent? _selectedContent;
  bool _loading = true;
  bool _busy = false;
  String? _message;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_load());
    });
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final list = await ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .listSnapshots(widget.machineId);
      if (!mounted) return;
      setState(() {
        _items = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _message = '加载快照失败：$e';
      });
    }
  }

  Future<void> _inspect(MCPClientSnapshot snap) async {
    setState(() => _busy = true);
    try {
      final content = await ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .getSnapshotContent(widget.machineId, snap.id);
      if (!mounted) return;
      setState(() {
        _selectedContent = content;
        _busy = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _message = '读取快照内容失败：$e';
      });
    }
  }

  Future<void> _restore(MCPClientSnapshot snap) async {
    final ok = await showMcpConfirmDialog(
      context,
      title: '确认回滚客户端配置',
      message:
          '将把 ${mcpClientDisplayName(snap.client)} 的配置恢复至该快照版本。\n'
          '恢复前监测端会自动再生成一份 pre_restore 安全备份，确保可逆。',
      confirmLabel: '确认回滚',
      danger: false,
    );
    if (!ok || !mounted) return;
    setState(() => _busy = true);
    try {
      final res = await ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .restoreSnapshot(widget.machineId, snap);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _message = res?.ok == true ? '快照回滚完成，并已创建回滚前备份' : '回滚未完成';
      });
      await _load();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _message = '回滚失败：$e';
      });
    }
  }

  Future<void> _delete(MCPClientSnapshot snap) async {
    setState(() => _busy = true);
    try {
      await ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .deleteSnapshot(widget.machineId, snapshotId: snap.id);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _message = '已删除快照';
      });
      await _load();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _message = '删除快照失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final desktopEdit = isMcpDesktopEditMode(context);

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
                      '配置快照历史与回滚 · ${widget.machineName}',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                    Text(
                      '每次一键接入与回滚前均自动保存快照，支持 SHA-256 校验安全回滚',
                      style: TextStyle(fontSize: 11.5, color: c.textTertiary),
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
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close_rounded, size: 18),
              ),
            ],
          ),
        ),
        Divider(height: 1, color: c.divider),
        if (_message != null)
          Container(
            color: c.primarySoft,
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
            child: Text(_message!, style: TextStyle(fontSize: 12, color: c.primary)),
          ),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
              : _items.isEmpty
                  ? Center(
                      child: Text(
                        '该设备尚无客户端配置快照',
                        style: TextStyle(color: c.textTertiary),
                      ),
                    )
                  : ListView(
                      padding: const EdgeInsets.all(16),
                      children: [
                        for (final snap in _items) ...[
                          Container(
                            margin: const EdgeInsets.only(bottom: 10),
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: c.card,
                              borderRadius: BorderRadius.circular(QingyaRadius.md),
                              border: Border.all(color: c.hairline),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 4,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    McpTagPill(
                                      label: mcpClientDisplayName(snap.client),
                                      color: c.primary,
                                      background: c.primarySoft,
                                    ),
                                    McpTagPill(
                                      label: snap.kind == kMCPSnapshotKindPreRestore
                                          ? '回滚前备份'
                                          : '写入前快照',
                                      color: c.textSecondary,
                                      background: c.surfaceSubtle,
                                    ),
                                    if (snap.matchesCurrent)
                                      McpTagPill(
                                        label: '与当前一致',
                                        color: c.done,
                                        background: c.doneSoft,
                                      ),
                                    Text(
                                      formatDateTimeCompact(snap.createdAt),
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: c.textTertiary,
                                        fontFeatures: kTabularFigures,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  snap.targetPath,
                                  style: qingyaMonoStyle(
                                    size: 11.5,
                                    color: c.textSecondary,
                                    tabular: false,
                                  ),
                                ),
                                if (snap.archivedUpstreams.isNotEmpty) ...[
                                  const SizedBox(height: 4),
                                  Text(
                                    '已归档旧服务：${snap.archivedUpstreams.join(', ')}',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: c.textTertiary,
                                    ),
                                  ),
                                ],
                                const SizedBox(height: 8),
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.end,
                                  children: [
                                    TextButton(
                                      onPressed: _busy ? null : () => _inspect(snap),
                                      child: const Text('对比内容'),
                                    ),
                                    if (desktopEdit) ...[
                                      TextButton(
                                        onPressed: _busy ? null : () => _delete(snap),
                                        child: Text(
                                          '删除',
                                          style: TextStyle(color: c.confirm),
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      McpSoftActionButton(
                                        label: '恢复快照',
                                        primary: true,
                                        compact: true,
                                        onTap: (_busy || snap.matchesCurrent)
                                            ? null
                                            : () => _restore(snap),
                                      ),
                                    ],
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ],
                        if (_selectedContent != null) ...[
                          const SizedBox(height: 8),
                          Container(
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: c.surfaceSubtle,
                              borderRadius: BorderRadius.circular(QingyaRadius.md),
                              border: Border.all(color: c.hairline),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '快照备份内容 (${_selectedContent!.snapshotBytes} B)',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: c.textSecondary,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                SelectableText(
                                  _selectedContent!.snapshotContent.isEmpty
                                      ? '（写入前文件不存在，恢复将移除该文件）'
                                      : _selectedContent!.snapshotContent,
                                  style: qingyaMonoStyle(
                                    size: 11.5,
                                    color: c.textPrimary,
                                    tabular: false,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
        ),
      ],
    );
  }
}

/// 展示可复制的客户端路由规则片段（贴入 AGENTS.md / CLAUDE.md 使用）。
Future<void> showMcpAgentRulesSheet(BuildContext context) {
  return showQingyaAdaptiveSheet<void>(
    context: context,
    desktopMaxWidth: 720,
    mobileHeightFactor: 0.9,
    expandMobileHeight: true,
    builder: (ctx) => const _McpAgentRulesBody(),
  );
}

class _McpAgentRulesBody extends StatelessWidget {
  const _McpAgentRulesBody();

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
                      '客户端路由规则片段',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                    Text(
                      '贴入客户端的 AGENTS.md 或 CLAUDE.md，供忽略 MCP 服务指令的客户端兜底',
                      style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                    ),
                  ],
                ),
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
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(QingyaRadius.md),
                border: Border.all(color: c.hairline),
              ),
              child: SelectableText(
                kMCPAgentRulesBlock,
                style: qingyaMonoStyle(
                  size: 12,
                  color: c.textSecondary,
                  height: 1.6,
                  tabular: false,
                ),
              ),
            ),
          ),
        ),
        Divider(height: 1, color: c.divider),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('关闭'),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: () =>
                    copyMcpText(context, '路由规则', kMCPAgentRulesBlock),
                icon: const Icon(Icons.copy_rounded, size: 15),
                label: const Text('复制规则'),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
