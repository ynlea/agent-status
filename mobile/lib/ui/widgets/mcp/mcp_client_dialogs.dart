import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../domain/formatters.dart';
import '../../../domain/mcp_agent_rules.dart';
import '../../../domain/mcp_models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/agent_icon.dart';
import '../common/glass_surface.dart';
import '../common/qingya_form_widgets.dart';
import 'mcp_common_widgets.dart';

String mcpSnapshotKindLabel(String kind) {
  return switch (kind.trim().toLowerCase()) {
    kMCPSnapshotKindPreRestore => '恢复前备份',
    kMCPSnapshotKindRemove => '移除前备份',
    _ => '修改前备份',
  };
}

/// 桌面端客户端差异预览与网关高级配置弹窗（写入前自动生成回滚快照）。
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
    desktopMaxWidth: 680,
    builder: (ctx) => _McpClientPreviewApplyBody(
      machineId: machineId,
      clientStatus: clientStatus,
      tokens: tokens,
      defaultServerKey: defaultServerKey,
    ),
  );
}

/// 可嵌入代理详情抽屉或独立弹窗的「网关高级接入配置 + 差异预览」组件。
class McpClientAdvancedConfigPanel extends ConsumerStatefulWidget {
  const McpClientAdvancedConfigPanel({
    super.key,
    required this.machineId,
    required this.clientStatus,
    required this.tokens,
    required this.defaultServerKey,
    this.autoLoadPreview = true,
    this.showSubmitButton = true,
    this.onApplied,
  });

  final String machineId;
  final MCPClientSetupStatus clientStatus;
  final List<MCPEntryToken> tokens;
  final String defaultServerKey;
  final bool autoLoadPreview;
  final bool showSubmitButton;
  final VoidCallback? onApplied;

  @override
  ConsumerState<McpClientAdvancedConfigPanel> createState() =>
      McpClientAdvancedConfigPanelState();
}

class McpClientAdvancedConfigPanelState
    extends ConsumerState<McpClientAdvancedConfigPanel> {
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
  bool _loading = false;
  bool _applying = false;
  bool _showPreview = false;
  MCPClientPreviewResult? _preview;
  String? _error;

  bool get isApplying => _applying;
  bool get isLoadingPreview => _loading;
  String? get errorText => _error;

  @override
  void initState() {
    super.initState();
    for (final t in widget.tokens) {
      if (t.clientKind == widget.clientStatus.client) {
        _tokenId = t.id;
        break;
      }
    }
    if (widget.autoLoadPreview) {
      _showPreview = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(loadPreview());
      });
    }
  }

  @override
  void dispose() {
    _serverKeyCtrl.dispose();
    super.dispose();
  }

  Future<void> loadPreview() async {
    setState(() {
      _showPreview = true;
      _loading = true;
      _error = null;
    });
    try {
      final res = await ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .previewClient(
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

  Future<bool> applyConfig() async {
    setState(() {
      _applying = true;
      _error = null;
    });
    try {
      final res = await ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .applyClient(
            machineId: widget.machineId,
            clientId: widget.clientStatus.client,
            targetPath: _targetPath,
            serverKey: _serverKeyCtrl.text.trim(),
            tokenId: _tokenId,
            archiveOldMcps: _archiveOld,
          );
      if (!mounted) return false;
      if (res != null && res.ok) {
        setState(() => _applying = false);
        ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(
                '已更新 ${widget.clientStatus.title} 网关配置（键名 ${res.serverKey}，原配置已备份）',
              ),
            ),
          );
        widget.onApplied?.call();
        if (_showPreview) {
          unawaited(loadPreview());
        }
        return true;
      } else {
        setState(() {
          _applying = false;
          _error = '保存网关配置未成功返回';
        });
        return false;
      }
    } catch (e) {
      if (!mounted) return false;
      setState(() {
        _applying = false;
        _error = '$e';
      });
      return false;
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

    final tokenOptions = <(String, String)>[
      const ('', '默认令牌'),
      for (final t in widget.tokens) (t.id, '${t.name} (${t.tokenSuffix})'),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        QingyaFormField(
          label: '网关服务键名',
          trailingHint: '留空使用默认键名 qingya',
          controller: _serverKeyCtrl,
          hintText: kMCPDefaultServerKey,
          monospace: true,
          onSubmitted: (_) {
            if (_showPreview) unawaited(loadPreview());
          },
        ),
        const SizedBox(height: 12),
        QingyaOptionPills<String>(
          label: '绑定入口令牌',
          value: tokenOptions.any((e) => e.$1 == _tokenId) ? _tokenId : '',
          options: tokenOptions,
          onChanged: (v) {
            setState(() => _tokenId = v);
            if (_showPreview) unawaited(loadPreview());
          },
        ),
        if (paths.length > 1) ...[
          const SizedBox(height: 12),
          QingyaOptionPills<String>(
            label: '目标配置文件',
            value: paths.contains(_targetPath) ? _targetPath : paths.first,
            options: [for (final p in paths) (p, p)],
            onChanged: (v) {
              setState(() => _targetPath = v);
              if (_showPreview) unawaited(loadPreview());
            },
          ),
        ],
        const SizedBox(height: 12),
        QingyaSwitchRow(
          title: '归档原有直连服务配置',
          subtitle: '清理该代理内原有的直连服务条目，并保存在备份快照中可随时恢复',
          value: _archiveOld,
          compact: true,
          onChanged: (v) {
            setState(() => _archiveOld = v);
            if (_showPreview) unawaited(loadPreview());
          },
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            QingyaInlineGhostPill(
              label: _showPreview ? '刷新差异预览' : '预览变更内容 (Diff)',
              icon: _showPreview
                  ? Icons.refresh_rounded
                  : Icons.difference_outlined,
              onTap: _loading ? null : () => unawaited(loadPreview()),
            ),
            const Spacer(),
            if (widget.showSubmitButton)
              McpSoftActionButton(
                label: widget.clientStatus.configured ? '更新网关配置' : '写入网关配置',
                icon: Icons.check_rounded,
                primary: true,
                compact: true,
                loading: _applying,
                onTap: _applying ? null : () => unawaited(applyConfig()),
              ),
          ],
        ),
        if (_error != null && widget.showSubmitButton) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
            decoration: BoxDecoration(
              color: c.confirmSoft,
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
            ),
            child: Text(
              _error!,
              style: TextStyle(fontSize: 12, color: c.confirm),
            ),
          ),
        ],
        if (_showPreview) ...[
          const SizedBox(height: 10),
          if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 20),
              child: Center(
                child: SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          else if (_preview != null)
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.5 : 0.75),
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
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: qingyaMonoStyle(
                            size: 11.5,
                            color: c.textSecondary,
                            tabular: false,
                          ),
                        ),
                      ),
                      if (_preview!.upToDate)
                        McpTagPill(
                          label: '与当前一致',
                          color: c.textSecondary,
                          background: c.card,
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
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
    );
  }
}

class _McpClientPreviewApplyBody extends StatefulWidget {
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
  State<_McpClientPreviewApplyBody> createState() =>
      _McpClientPreviewApplyBodyState();
}

class _McpClientPreviewApplyBodyState
    extends State<_McpClientPreviewApplyBody> {
  final _panelKey = GlobalKey<McpClientAdvancedConfigPanelState>();
  bool _saving = false;
  String? _error;

  Future<void> _submit() async {
    final panel = _panelKey.currentState;
    if (panel == null) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    final ok = await panel.applyConfig();
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop(true);
    } else {
      setState(() {
        _saving = false;
        _error = panel.errorText;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return QingyaModalScaffold(
      title: '网关接入配置 · ${widget.clientStatus.title}',
      subtitle:
          '格式 ${widget.clientStatus.format.toUpperCase()} · 修改前自动生成备份快照，可随时恢复',
      errorText: _error,
      confirmLabel: '保存并写入',
      confirmIcon: Icons.check_rounded,
      confirmLoading: _saving,
      onConfirm: _saving ? null : () => unawaited(_submit()),
      child: McpClientAdvancedConfigPanel(
        key: _panelKey,
        machineId: widget.machineId,
        clientStatus: widget.clientStatus,
        tokens: widget.tokens,
        defaultServerKey: widget.defaultServerKey,
        autoLoadPreview: true,
        showSubmitButton: false,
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
  String? filterClientId,
}) {
  return showQingyaAdaptiveSheet<void>(
    context: context,
    desktopMaxWidth: 680,
    mobileHeightFactor: 0.88,
    expandMobileHeight: true,
    builder: (ctx) => _McpSnapshotsSheet(
      machineId: machineId,
      machineName: machineName,
      filterClientId: filterClientId,
    ),
  );
}

class _McpSnapshotsSheet extends StatefulWidget {
  const _McpSnapshotsSheet({
    required this.machineId,
    required this.machineName,
    this.filterClientId,
  });

  final String machineId;
  final String machineName;
  final String? filterClientId;

  @override
  State<_McpSnapshotsSheet> createState() => _McpSnapshotsSheetState();
}

class _McpSnapshotsSheetState extends State<_McpSnapshotsSheet> {
  final _listKey = GlobalKey<McpSnapshotsListViewState>();

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return QingyaModalScaffold(
      title: '网关配置快照 · ${widget.machineName}',
      subtitle: '自动保存接入、移除与恢复前的配置文件备份，支持对比与一键恢复',
      scrollable: false,
      showFooter: false,
      bodyPadding: EdgeInsets.zero,
      headerTrailing: IconButton(
        tooltip: '刷新快照',
        visualDensity: VisualDensity.compact,
        onPressed: () => _listKey.currentState?.reload(),
        icon: Icon(Icons.refresh_rounded, size: 18, color: c.textSecondary),
      ),
      child: McpSnapshotsListView(
        key: _listKey,
        machineId: widget.machineId,
        filterClientId: widget.filterClientId,
      ),
    );
  }
}

/// 可嵌入统一快照弹窗的网关配置快照列表。
class McpSnapshotsListView extends ConsumerStatefulWidget {
  const McpSnapshotsListView({
    super.key,
    required this.machineId,
    this.filterClientId,
  });

  final String machineId;
  final String? filterClientId;

  @override
  ConsumerState<McpSnapshotsListView> createState() =>
      McpSnapshotsListViewState();
}

class McpSnapshotsListViewState extends ConsumerState<McpSnapshotsListView> {
  List<MCPClientSnapshot> _items = const [];
  MCPClientSnapshotContent? _selectedContent;
  bool _loading = true;
  bool _busy = false;
  String? _message;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(reload());
    });
  }

  Future<void> reload() async {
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
      title: '恢复网关配置快照',
      message:
          '将把 ${mcpClientDisplayName(snap.client)} 的配置文件恢复到该快照时间点。\n'
          '恢复前会自动再保留一份当前状态备份，确保操作可逆。',
      confirmLabel: '确认恢复',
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
        _message = res?.ok == true ? '已恢复至所选快照，并保留了恢复前备份' : '恢复未完成';
      });
      await reload();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _message = '恢复失败：$e';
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
      await reload();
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
    final filterNorm = (widget.filterClientId ?? '').trim().toLowerCase();
    final filtered = filterNorm.isEmpty
        ? _items
        : _items
            .where((s) => s.client.trim().toLowerCase() == filterNorm)
            .toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_message != null)
          Container(
            color: c.surfaceSubtle,
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
            child: Text(
              _message!,
              style: TextStyle(fontSize: 12, color: c.textSecondary),
            ),
          ),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
              : filtered.isEmpty
                  ? Center(
                      child: Text(
                        filterNorm.isEmpty
                            ? '当前设备暂无网关配置快照'
                            : '该代理暂无网关配置快照',
                        style: TextStyle(fontSize: 13, color: c.textTertiary),
                      ),
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
                      itemCount: filtered.length +
                          (_selectedContent != null ? 1 : 0),
                      separatorBuilder: (_, __) => const SizedBox(height: 10),
                      itemBuilder: (context, idx) {
                        if (idx >= filtered.length) {
                          return Container(
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: c.surfaceSubtle.withValues(
                                alpha: c.isDark ? 0.55 : 0.72,
                              ),
                              borderRadius:
                                  BorderRadius.circular(QingyaRadius.md),
                              border: Border.all(color: c.hairline),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Row(
                                  children: [
                                    Text(
                                      '快照备份内容 (${_selectedContent!.snapshotBytes} B)',
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w600,
                                        color: c.textPrimary,
                                      ),
                                    ),
                                    const Spacer(),
                                    QingyaInlineGhostPill(
                                      label: '收起',
                                      onTap: () => setState(
                                        () => _selectedContent = null,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                ConstrainedBox(
                                  constraints:
                                      const BoxConstraints(maxHeight: 240),
                                  child: SingleChildScrollView(
                                    child: SelectableText(
                                      _selectedContent!.snapshotContent.isEmpty
                                          ? '（操作前文件不存在，恢复后将移除该文件）'
                                          : _selectedContent!.snapshotContent,
                                      style: qingyaMonoStyle(
                                        size: 11.5,
                                        color: c.textSecondary,
                                        tabular: false,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          );
                        }
                        final snap = filtered[idx];
                        return Container(
                          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                          decoration: BoxDecoration(
                            color: c.surfaceSubtle.withValues(
                              alpha: c.isDark ? 0.42 : 0.58,
                            ),
                            borderRadius:
                                BorderRadius.circular(QingyaRadius.md),
                            border: Border.all(color: c.hairline),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  AgentIcon(
                                    agent: snap.client,
                                    size: 16,
                                    framed: true,
                                    frameSize: 32,
                                    borderRadius: QingyaRadius.sm,
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Wrap(
                                          spacing: 6,
                                          runSpacing: 4,
                                          crossAxisAlignment:
                                              WrapCrossAlignment.center,
                                          children: [
                                            Text(
                                              mcpClientDisplayName(snap.client),
                                              style: TextStyle(
                                                fontSize: 13.5,
                                                fontWeight: FontWeight.w600,
                                                color: c.textPrimary,
                                              ),
                                            ),
                                            McpTagPill(
                                              label: mcpSnapshotKindLabel(
                                                snap.kind,
                                              ),
                                              color: c.textSecondary,
                                              background: c.card,
                                            ),
                                            if (snap.matchesCurrent)
                                              McpTagPill(
                                                label: '与当前一致',
                                                color: c.done,
                                                background: c.doneSoft,
                                              ),
                                          ],
                                        ),
                                        const SizedBox(height: 4),
                                        Text(
                                          snap.targetPath,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: qingyaMonoStyle(
                                            size: 11.5,
                                            color: c.textTertiary,
                                            tabular: false,
                                          ),
                                        ),
                                        if (snap
                                            .archivedUpstreams.isNotEmpty) ...[
                                          const SizedBox(height: 3),
                                          Text(
                                            '含归档旧服务：${snap.archivedUpstreams.join(', ')}',
                                            style: TextStyle(
                                              fontSize: 11,
                                              color: c.textTertiary,
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    formatDateTimeCompact(snap.createdAt),
                                    style: qingyaMonoStyle(
                                      size: 11,
                                      color: c.textTertiary,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 10),
                              Divider(height: 1, color: c.divider),
                              const SizedBox(height: 8),
                              Row(
                                children: [
                                  QingyaInlineGhostPill(
                                    label: '查看内容',
                                    onTap: _busy ? null : () => _inspect(snap),
                                  ),
                                  if (desktopEdit) ...[
                                    const SizedBox(width: 6),
                                    QingyaInlineGhostPill(
                                      label: '删除',
                                      accent: c.confirm,
                                      onTap: _busy ? null : () => _delete(snap),
                                    ),
                                  ],
                                  const Spacer(),
                                  if (desktopEdit)
                                    McpSoftActionButton(
                                      label: '恢复快照',
                                      icon: Icons.restore_rounded,
                                      compact: true,
                                      onTap: (_busy || snap.matchesCurrent)
                                          ? null
                                          : () => _restore(snap),
                                    ),
                                ],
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

/// 展示可复制的客户端路由规则片段（贴入 AGENTS.md / CLAUDE.md 使用）。
Future<void> showMcpAgentRulesSheet(BuildContext context) {
  return showQingyaAdaptiveSheet<void>(
    context: context,
    desktopMaxWidth: 680,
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
    return QingyaModalScaffold(
      title: '客户端路由规则片段',
      subtitle: '可贴入 AGENTS.md 或 CLAUDE.md，帮助编码代理优先按网关说明调用工具',
      cancelLabel: '关闭',
      confirmLabel: '复制规则',
      confirmIcon: Icons.copy_rounded,
      onConfirm: () => copyMcpText(context, '路由规则', kMCPAgentRulesBlock),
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
    );
  }
}
