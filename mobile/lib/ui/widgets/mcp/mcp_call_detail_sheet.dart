import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../domain/formatters.dart';
import '../../../domain/mcp_models.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import '../common/agent_icon.dart';
import 'mcp_common_widgets.dart';

/// 手机端与桌面端共用的调用明细（宽屏右侧抽屉，手机底部弹层）与一键重放面板。
Future<void> showMcpCallDetailSheet(
  BuildContext context,
  WidgetRef ref, {
  required MCPCallSummary summary,
}) {
  return showMcpDetailPanel<void>(
    context,
    title: summary.toolName.isNotEmpty ? summary.toolName : '调用明细',
    drawerWidth: 660,
    child: _McpCallDetailBody(summary: summary),
  );
}

class _McpCallDetailBody extends ConsumerStatefulWidget {
  const _McpCallDetailBody({required this.summary});

  final MCPCallSummary summary;

  @override
  ConsumerState<_McpCallDetailBody> createState() => _McpCallDetailBodyState();
}

class _McpCallDetailBodyState extends ConsumerState<_McpCallDetailBody> {
  MCPCallDetail? _detail;
  bool _loadingDetail = false;
  String? _detailError;

  bool _replaying = false;
  MCPToolTestResult? _replayResult;
  String? _replayError;
  final _overrideArgsCtrl = TextEditingController();
  bool _showOverrideArgs = false;

  @override
  void initState() {
    super.initState();
    if (widget.summary.hasDetail) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_fetchDetail());
      });
    }
  }

  @override
  void dispose() {
    _overrideArgsCtrl.dispose();
    super.dispose();
  }

  Future<void> _fetchDetail() async {
    setState(() {
      _loadingDetail = true;
      _detailError = null;
    });
    try {
      final detail = await ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .getCallDetail(widget.summary.machineId, widget.summary.callId);
      if (!mounted) return;
      setState(() {
        _detail = detail;
        _loadingDetail = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingDetail = false;
        _detailError = '$e';
      });
    }
  }

  Future<void> _replay() async {
    dynamic customArgs;
    if (_showOverrideArgs && _overrideArgsCtrl.text.trim().isNotEmpty) {
      try {
        customArgs = jsonDecode(_overrideArgsCtrl.text.trim());
      } catch (e) {
        setState(() => _replayError = '参数 JSON 格式无效：$e');
        return;
      }
    }
    setState(() {
      _replaying = true;
      _replayError = null;
      _replayResult = null;
    });
    try {
      final res = await ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .replayCall(
            widget.summary.machineId,
            widget.summary.callId,
            arguments: customArgs,
          );
      if (!mounted) return;
      setState(() {
        _replaying = false;
        _replayResult = res;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _replaying = false;
        _replayError = '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final s = widget.summary;
    final desktopEdit = isMcpDesktopEditMode(context);

    final agentSlug = mcpClientAgentSlug(
      s.clientKind,
      fallbackName: s.clientName,
    );

    return Material(
      type: MaterialType.transparency,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 14, 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                AgentIcon(
                  agent: agentSlug,
                  size: 18,
                  framed: true,
                  frameSize: 34,
                  borderRadius: 9,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          McpCallStatusPill(status: s.status),
                          McpTagPill(
                            label: '已脱敏',
                            color: c.done,
                            background: c.doneSoft,
                            icon: Icons.verified_user_outlined,
                          ),
                          if (s.requestBytes + s.responseBytes > 0)
                            McpTagPill(
                              label:
                                  '${formatMemoryBytes(s.requestBytes, empty: '0B')} → ${formatMemoryBytes(s.responseBytes, empty: '0B')}',
                              color: c.textSecondary,
                              background: c.surfaceSubtle,
                              mono: true,
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        s.toolName,
                        style: qingyaMonoStyle(
                          size: 14.5,
                          weight: FontWeight.w600,
                          color: c.textPrimary,
                          tabular: false,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        [
                          s.serviceId,
                          if (s.machineName.isNotEmpty) s.machineName,
                          if (s.clientName.isNotEmpty) s.clientName,
                          formatDurationMs(s.durationMs),
                          formatDateTimeCompact(s.occurredAt),
                        ].join(' · '),
                        style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '关闭',
                  onPressed: () {
                    final drawer = QingyaDrawerStack.maybeOf(context);
                    if (drawer != null) {
                      drawer.pop();
                    } else {
                      Navigator.of(context).pop();
                    }
                  },
                  icon: Icon(Icons.close_rounded, color: c.textSecondary),
                ),
              ],
            ),
          ),
        Divider(height: 1, color: c.divider),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
            children: [
              if (s.errorSummary.isNotEmpty) ...[
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: c.confirmSoft,
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                  ),
                  child: Text(
                    s.errorSummary,
                    style: TextStyle(fontSize: 12.5, color: c.confirm),
                  ),
                ),
                const SizedBox(height: 14),
              ],
              if (!s.hasDetail)
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: c.surfaceSubtle,
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                  ),
                  child: Text(
                    '该调用未保存本机明细载荷（可能被策略拦截或关闭了载荷留存）。',
                    style: TextStyle(fontSize: 12.5, color: c.textSecondary),
                  ),
                )
              else if (_loadingDetail)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 28),
                  child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
                )
              else if (_detailError != null)
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: c.confirmSoft,
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '拉取本机脱敏明细失败：$_detailError',
                          style: TextStyle(fontSize: 12, color: c.confirm),
                        ),
                      ),
                      TextButton(
                        onPressed: _fetchDetail,
                        child: const Text('重试'),
                      ),
                    ],
                  ),
                )
              else if (_detail != null) ...[
                _PayloadBox(
                  title: '脱敏请求参数',
                  truncated: _detail!.requestTruncated,
                  content: prettyFormatMcpJson(_detail!.requestJson),
                ),
                const SizedBox(height: 12),
                _PayloadBox(
                  title: '脱敏响应结果',
                  truncated: _detail!.responseTruncated,
                  content: prettyFormatMcpJson(_detail!.responseJson),
                ),
              ],
              const SizedBox(height: 16),
              if (desktopEdit && s.hasDetail) ...[
                InkWell(
                  onTap: () =>
                      setState(() => _showOverrideArgs = !_showOverrideArgs),
                  borderRadius: BorderRadius.circular(QingyaRadius.sm),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Row(
                      children: [
                        Icon(
                          _showOverrideArgs
                              ? Icons.expand_less_rounded
                              : Icons.expand_more_rounded,
                          size: 18,
                          color: c.textSecondary,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          '重放前覆写 JSON 参数（可选）',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: c.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (_showOverrideArgs) ...[
                  const SizedBox(height: 6),
                  TextField(
                    controller: _overrideArgsCtrl,
                    maxLines: 4,
                    style: qingyaMonoStyle(size: 12, color: c.textPrimary),
                    decoration: const InputDecoration(
                      hintText: '{"key": "value"}',
                      isDense: true,
                    ),
                  ),
                ],
                const SizedBox(height: 10),
              ],
              if (_replayError != null) ...[
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: c.confirmSoft,
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                  ),
                  child: Text(
                    _replayError!,
                    style: TextStyle(fontSize: 12, color: c.confirm),
                  ),
                ),
                const SizedBox(height: 10),
              ],
              if (_replayResult != null) ...[
                _ReplayResultCard(result: _replayResult!),
                const SizedBox(height: 10),
              ],
            ],
          ),
        ),
        Divider(height: 1, color: c.divider),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 14),
          child: Row(
            children: [
              if (s.hasDetail)
                McpSoftActionButton(
                  label: '刷新明细',
                  icon: Icons.refresh_rounded,
                  compact: true,
                  loading: _loadingDetail,
                  onTap: _loadingDetail ? null : _fetchDetail,
                ),
              const Spacer(),
              McpSoftActionButton(
                label: _replaying ? '重放中…' : '重新执行',
                icon: Icons.replay_rounded,
                primary: true,
                compact: true,
                loading: _replaying,
                onTap: (!s.hasDetail || _replaying) ? null : _replay,
              ),
            ],
          ),
        ),
        ],
      ),
    );
  }
}

class _PayloadBox extends StatelessWidget {
  const _PayloadBox({
    required this.title,
    required this.content,
    this.truncated = false,
  });

  final String title;
  final String content;
  final bool truncated;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      decoration: BoxDecoration(
        color: c.surfaceSubtle,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        border: Border.all(color: c.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 8, 6),
            child: Row(
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.textSecondary,
                  ),
                ),
                if (truncated) ...[
                  const SizedBox(width: 8),
                  McpTagPill(
                    label: '已截断 ≤48KB',
                    color: c.working,
                    background: c.workingSoft,
                  ),
                ],
                const Spacer(),
                if (content.isNotEmpty)
                  IconButton(
                    tooltip: '复制',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => copyMcpText(context, title, content),
                    icon: Icon(
                      Icons.copy_rounded,
                      size: 15,
                      color: c.textSecondary,
                    ),
                  ),
              ],
            ),
          ),
          Divider(height: 1, color: c.divider),
          Padding(
            padding: const EdgeInsets.all(12),
            child: SelectableText(
              content.isEmpty ? '（空）' : content,
              style: qingyaMonoStyle(
                size: 11.5,
                color: c.textPrimary,
                height: 1.5,
                tabular: false,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ReplayResultCard extends StatelessWidget {
  const _ReplayResultCard({required this.result});

  final MCPToolTestResult result;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final ok = result.ok && !result.isError;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: ok ? c.doneSoft : c.confirmSoft,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        border: Border.all(
          color: (ok ? c.done : c.confirm).withValues(alpha: 0.25),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                ok ? Icons.check_circle_outline_rounded : Icons.error_outline_rounded,
                size: 16,
                color: ok ? c.done : c.confirm,
              ),
              const SizedBox(width: 6),
              Text(
                ok
                    ? '重放成功 · ${formatDurationMs(result.durationMs)}'
                    : '重放返回异常 · ${formatDurationMs(result.durationMs)}',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: ok ? c.done : c.confirm,
                ),
              ),
            ],
          ),
          if (result.error.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              result.error,
              style: TextStyle(fontSize: 12, color: c.confirm),
            ),
          ],
          if (result.content.isNotEmpty) ...[
            const SizedBox(height: 8),
            for (final block in result.content)
              if (block.text.isNotEmpty)
                SelectableText(
                  block.text,
                  style: qingyaMonoStyle(
                    size: 11.5,
                    color: c.textPrimary,
                    height: 1.45,
                    tabular: false,
                  ),
                ),
          ] else if (result.redactedResponse.isNotEmpty) ...[
            const SizedBox(height: 8),
            SelectableText(
              prettyFormatMcpJson(result.redactedResponse),
              style: qingyaMonoStyle(
                size: 11.5,
                color: c.textPrimary,
                height: 1.45,
                tabular: false,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
