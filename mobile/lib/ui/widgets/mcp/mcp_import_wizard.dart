import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../domain/mcp_models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/glass_surface.dart';
import 'mcp_common_widgets.dart';

/// 一键扫描并聚合导入本机多渠道 MCP 配置向导弹窗。
/// 打开后自动触发 16 类客户端扫描去重，勾选确认后直接导入并刷新当前服务列表。
Future<MCPClientImportResult?> showMcpImportWizardDialog(
  BuildContext context, {
  required String machineId,
  required String machineName,
}) {
  return showQingyaAdaptiveSheet<MCPClientImportResult>(
    context: context,
    desktopMaxWidth: 660,
    mobileHeightFactor: 0.88,
    expandMobileHeight: true,
    builder: (ctx) => _McpImportWizardBody(
      machineId: machineId,
      machineName: machineName,
    ),
  );
}

class _McpImportWizardBody extends ConsumerStatefulWidget {
  const _McpImportWizardBody({
    required this.machineId,
    required this.machineName,
  });

  final String machineId;
  final String machineName;

  @override
  ConsumerState<_McpImportWizardBody> createState() =>
      _McpImportWizardBodyState();
}

class _McpImportWizardBodyState extends ConsumerState<_McpImportWizardBody> {
  final Map<String, bool> _checked = {};
  final Map<String, String> _targets = {};
  bool _extractSecrets = true;
  bool _overwriteExisting = false;
  bool _scanning = false;
  bool _importing = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final existing =
          ref.read(mcpGatewayRepositoryProvider).scanResults[widget.machineId];
      if (existing == null) {
        unawaited(_runScan());
      } else {
        _seedSelections(existing.candidates);
        setState(() {});
      }
    });
  }

  void _seedSelections(List<MCPImportCandidate> candidates) {
    for (final cand in candidates) {
      _checked.putIfAbsent(cand.id, () => cand.skippedReason.isEmpty);
      _targets.putIfAbsent(
        cand.id,
        () => cand.defaultTarget.isNotEmpty
            ? cand.defaultTarget
            : (cand.isRemote
                ? kMCPImportTargetGlobal
                : kMCPImportTargetDeviceOverride),
      );
    }
  }

  Future<void> _runScan() async {
    setState(() {
      _scanning = true;
      _error = null;
    });
    try {
      final res = await ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .scanClients(widget.machineId);
      if (!mounted) return;
      if (res != null) {
        _seedSelections(res.candidates);
      } else {
        _error = ref.read(mcpGatewayRepositoryProvider).error ?? '未能获取扫描结果';
      }
    } catch (e) {
      if (mounted) _error = '$e';
    } finally {
      if (mounted) setState(() => _scanning = false);
    }
  }

  Future<void> _submitImport(List<MCPImportCandidate> candidates) async {
    final selections = <MCPImportSelection>[
      for (final c in candidates)
        if (_checked[c.id] == true && c.skippedReason.isEmpty)
          MCPImportSelection(
            candidateId: c.id,
            sourceClient: c.sourceClient,
            sourcePath: c.sourcePath,
            rawName: c.rawName,
            target: _targets[c.id] ?? c.defaultTarget,
            upstreamId: c.suggestedId,
            overwrite: _overwriteExisting,
            extractSecrets: _extractSecrets,
          ),
    ];
    if (selections.isEmpty) {
      setState(() => _error = '请至少勾选一项要导入的服务');
      return;
    }

    setState(() {
      _importing = true;
      _error = null;
    });
    try {
      final res = await ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .importCandidates(widget.machineId, selections);
      if (!mounted) return;
      if (res != null) {
        Navigator.of(context).pop(res);
      } else {
        setState(() {
          _error = ref.read(mcpGatewayRepositoryProvider).error ?? '导入未完成，请重试';
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final mcpState = ref.watch(mcpGatewayRepositoryProvider);
    final scan = mcpState.scanResults[widget.machineId];
    final candidates = scan?.candidates ?? const <MCPImportCandidate>[];
    if (candidates.isNotEmpty) {
      _seedSelections(candidates);
    }

    final importable =
        candidates.where((e) => e.skippedReason.isEmpty).toList();
    final selectedCount =
        importable.where((e) => _checked[e.id] == true).length;
    final sourceClients = {
      for (final e in candidates) mcpClientDisplayName(e.sourceClient),
    }.toList();

    return Material(
      type: MaterialType.transparency,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '一键导入本机配置',
                        style: TextStyle(
                          fontSize: 16.5,
                          fontWeight: FontWeight.w700,
                          color: c.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        '扫描 ${widget.machineName} 上各客户端已有的工具配置，自动去重合并',
                        style: TextStyle(fontSize: 12.5, color: c.textTertiary),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '重新扫描',
                  onPressed: (_scanning || _importing) ? null : _runScan,
                  icon: _scanning
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.refresh_rounded, size: 19),
                ),
                IconButton(
                  tooltip: '关闭',
                  onPressed: _importing ? null : () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded, size: 19),
                ),
              ],
            ),
            if (_error != null) ...[
              const SizedBox(height: 10),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: c.confirmSoft,
                  borderRadius: BorderRadius.circular(QingyaRadius.sm),
                ),
                child: Text(
                  _error!,
                  style: TextStyle(fontSize: 12.5, color: c.confirm),
                ),
              ),
            ],
            const SizedBox(height: 14),
            Flexible(
              child: _scanning && scan == null
                  ? Padding(
                      padding: const EdgeInsets.symmetric(vertical: 48),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          CircularProgressIndicator(
                            strokeWidth: 2,
                            color: c.primary,
                          ),
                          const SizedBox(height: 14),
                          Text(
                            '正在扫描本机 16 个客户端的配置文件…',
                            style: TextStyle(
                              fontSize: 13,
                              color: c.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    )
                  : candidates.isEmpty
                      ? Padding(
                          padding: const EdgeInsets.symmetric(vertical: 36),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.check_circle_outline_rounded,
                                size: 32,
                                color: c.done,
                              ),
                              const SizedBox(height: 10),
                              Text(
                                '没有发现待导入的新配置',
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  color: c.textPrimary,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                '这台设备各客户端里已有的服务都已导入，或尚未配置其他工具。',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: c.textTertiary,
                                ),
                              ),
                            ],
                          ),
                        )
                      : Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            // 来源渠道聚合提示 + 全选/取消全选
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    '从 ${sourceClients.take(4).join('、')}${sourceClients.length > 4 ? ' 等 ${sourceClients.length} 个渠道' : ''}找到 ${candidates.length} 项服务',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      color: c.textSecondary,
                                    ),
                                  ),
                                ),
                                TextButton(
                                  onPressed: importable.isEmpty
                                      ? null
                                      : () {
                                          final allOn =
                                              selectedCount == importable.length;
                                          setState(() {
                                            for (final item in importable) {
                                              _checked[item.id] = !allOn;
                                            }
                                          });
                                        },
                                  style: TextButton.styleFrom(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 4,
                                    ),
                                    minimumSize: Size.zero,
                                  ),
                                  child: Text(
                                    selectedCount == importable.length
                                        ? '取消全选'
                                        : '全选',
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Flexible(
                              child: Container(
                                decoration: BoxDecoration(
                                  color: c.surfaceSubtle.withValues(alpha: 0.55),
                                  borderRadius:
                                      BorderRadius.circular(QingyaRadius.md),
                                  border: Border.all(color: c.hairline),
                                ),
                                child: ListView.separated(
                                  shrinkWrap: true,
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 4,
                                  ),
                                  itemCount: candidates.length,
                                  separatorBuilder: (_, __) => Divider(
                                    height: 1,
                                    indent: 44,
                                    color: c.divider,
                                  ),
                                  itemBuilder: (ctx, i) {
                                    final cand = candidates[i];
                                    final skipped =
                                        cand.skippedReason.isNotEmpty;
                                    final target =
                                        _targets[cand.id] ?? cand.defaultTarget;
                                    final isGlobal =
                                        target == kMCPImportTargetGlobal;
                                    final title = cand
                                            .redactedDefinition
                                            .title
                                            .trim()
                                            .isNotEmpty
                                        ? cand.redactedDefinition.title
                                        : (cand.suggestedId.isNotEmpty
                                            ? cand.suggestedId
                                            : cand.rawName);
                                    return Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 8,
                                      ),
                                      child: Row(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.center,
                                        children: [
                                          Checkbox(
                                            value: !skipped &&
                                                (_checked[cand.id] == true),
                                            onChanged: skipped
                                                ? null
                                                : (v) => setState(
                                                      () => _checked[cand.id] =
                                                          v ?? false,
                                                    ),
                                          ),
                                          Expanded(
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Text(
                                                  title,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 13.5,
                                                    fontWeight: FontWeight.w600,
                                                    color: skipped
                                                        ? c.textTertiary
                                                        : c.textPrimary,
                                                  ),
                                                ),
                                                const SizedBox(height: 2),
                                                Text(
                                                  [
                                                    '来自 ${mcpClientDisplayName(cand.sourceClient)}',
                                                    cand.isRemote
                                                        ? '远程服务'
                                                        : '本机命令',
                                                    if (cand.detectedSecrets
                                                        .isNotEmpty)
                                                      '含 ${cand.detectedSecrets.length} 项密钥',
                                                    if (skipped)
                                                      cand.skippedReason,
                                                  ].join(' · '),
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 11.5,
                                                    color: skipped
                                                        ? c.working
                                                        : c.textTertiary,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          if (!skipped) ...[
                                            const SizedBox(width: 8),
                                            _ScopeMiniToggle(
                                              isGlobal: isGlobal,
                                              onChanged: (nextGlobal) =>
                                                  setState(() {
                                                _targets[cand.id] = nextGlobal
                                                    ? kMCPImportTargetGlobal
                                                    : kMCPImportTargetDeviceOverride;
                                              }),
                                            ),
                                          ],
                                        ],
                                      ),
                                    );
                                  },
                                ),
                              ),
                            ),
                            const SizedBox(height: 10),
                            Wrap(
                              spacing: 16,
                              runSpacing: 4,
                              children: [
                                InkWell(
                                  borderRadius:
                                      BorderRadius.circular(QingyaRadius.xs),
                                  onTap: () => setState(
                                    () => _extractSecrets = !_extractSecrets,
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Checkbox(
                                        visualDensity: VisualDensity.compact,
                                        value: _extractSecrets,
                                        onChanged: (v) => setState(
                                          () => _extractSecrets = v ?? true,
                                        ),
                                      ),
                                      Text(
                                        '自动保护敏感密钥',
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          color: c.textSecondary,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                InkWell(
                                  borderRadius:
                                      BorderRadius.circular(QingyaRadius.xs),
                                  onTap: () => setState(
                                    () => _overwriteExisting =
                                        !_overwriteExisting,
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Checkbox(
                                        visualDensity: VisualDensity.compact,
                                        value: _overwriteExisting,
                                        onChanged: (v) => setState(
                                          () => _overwriteExisting = v ?? false,
                                        ),
                                      ),
                                      Text(
                                        '覆盖同名服务',
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          color: c.textSecondary,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
            ),
            const SizedBox(height: 14),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed:
                      _importing ? null : () => Navigator.of(context).pop(),
                  child: const Text('取消'),
                ),
                const SizedBox(width: 8),
                McpSoftActionButton(
                  label: _importing ? '导入中…' : '确认导入 ($selectedCount)',
                  primary: true,
                  loading: _importing,
                  onTap: (_scanning || _importing || selectedCount == 0)
                      ? null
                      : () => unawaited(_submitImport(candidates)),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _ScopeMiniToggle extends StatelessWidget {
  const _ScopeMiniToggle({
    required this.isGlobal,
    required this.onChanged,
  });

  final bool isGlobal;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        border: Border.all(color: c.hairline),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _opt(c, '共享', isGlobal, () => onChanged(true)),
          _opt(c, '仅本机', !isGlobal, () => onChanged(false)),
        ],
      ),
    );
  }

  Widget _opt(
    QingyaPalette c,
    String label,
    bool active,
    VoidCallback onTap,
  ) {
    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.xs),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: active ? c.primarySoft : Colors.transparent,
          borderRadius: BorderRadius.circular(QingyaRadius.xs),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: active ? FontWeight.w600 : FontWeight.w400,
            color: active ? c.primary : c.textTertiary,
          ),
        ),
      ),
    );
  }
}
