import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../domain/formatters.dart';
import '../../../domain/mcp_models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../empty_state.dart';
import 'mcp_call_detail_sheet.dart';
import 'mcp_common_widgets.dart';

/// Tab 3：简洁清爽的工具调用记录，点选任意一行可拉取本机脱敏参数与重放。
class McpCallsTab extends ConsumerStatefulWidget {
  const McpCallsTab({
    super.key,
    required this.state,
    required this.machine,
  });

  final McpGatewayState state;
  final MCPMachineOverviewItem? machine;

  @override
  ConsumerState<McpCallsTab> createState() => _McpCallsTabState();
}

class _McpCallsTabState extends ConsumerState<McpCallsTab> {
  final _searchCtrl = TextEditingController();
  Timer? _debounce;

  @override
  void dispose() {
    _debounce?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _applyFilter(McpCallsFilter next) {
    unawaited(
      ref.read(mcpGatewayRepositoryProvider.notifier).loadCalls(filter: next),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final filter = widget.state.callsFilter;
    final page = widget.state.callsPage;
    final counts = page?.counts ?? const MCPCallStatusCounts();
    final items = page?.items ?? const <MCPCallSummary>[];
    final analytics = widget.state.analytics;

    final subtitleParts = <String>[
      if (analytics != null && analytics.counts.all > 0) ...[
        '近 7 天 ${formatCompactInt(analytics.counts.all)} 次',
        '成功率 ${((1 - analytics.counts.errorRate) * 100).toStringAsFixed(0)}%',
        '均耗 ${formatDurationMs(analytics.avgDurationMs)}',
      ] else
        '点选记录可查看本机脱敏详情并重放',
    ];

    return DashboardCard(
      title: '调用记录',
      subtitle: subtitleParts.join(' · '),
      trailing: IconButton(
        tooltip: '刷新',
        onPressed: () => _applyFilter(filter),
        icon: widget.state.callsLoading
            ? const SizedBox(
                width: 15,
                height: 15,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.refresh_rounded, size: 18),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              SizedBox(
                width: 240,
                child: TextField(
                  controller: _searchCtrl,
                  decoration: InputDecoration(
                    isDense: true,
                    prefixIcon: const Icon(Icons.search_rounded, size: 16),
                    hintText: '搜索工具名或报错…',
                    suffixIcon: _searchCtrl.text.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(Icons.close_rounded, size: 15),
                            onPressed: () {
                              _searchCtrl.clear();
                              _applyFilter(filter.copyWith(keyword: ''));
                            },
                          ),
                  ),
                  onChanged: (v) {
                    setState(() {});
                    _debounce?.cancel();
                    _debounce = Timer(const Duration(milliseconds: 280), () {
                      _applyFilter(filter.copyWith(keyword: v.trim()));
                    });
                  },
                ),
              ),
              _statusChip(
                c,
                label: '全部 (${counts.all})',
                selected: filter.status.isEmpty,
                onTap: () => _applyFilter(filter.copyWith(status: '')),
              ),
              _statusChip(
                c,
                label: '成功 (${counts.ok})',
                selected: filter.status == kMCPCallStatusOK,
                onTap: () =>
                    _applyFilter(filter.copyWith(status: kMCPCallStatusOK)),
              ),
              _statusChip(
                c,
                label: '失败 (${counts.toolError + counts.failed + counts.blocked})',
                selected: filter.status == kMCPCallStatusToolError,
                onTap: () => _applyFilter(
                  filter.copyWith(status: kMCPCallStatusToolError),
                ),
              ),
              if (widget.machine != null)
                _statusChip(
                  c,
                  label: filter.machineId == widget.machine!.machineId
                      ? '仅看 ${widget.machine!.machineName}'
                      : '只看当前设备',
                  selected: filter.machineId == widget.machine!.machineId,
                  onTap: () => _applyFilter(
                    filter.copyWith(
                      machineId: filter.machineId == widget.machine!.machineId
                          ? ''
                          : widget.machine!.machineId,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 12),
          if (items.isEmpty)
            const EmptyState(
              compact: true,
              icon: Icons.history_rounded,
              title: '暂无调用记录',
              subtitle: '客户端通过网关调用工具后，记录会自动出现在这里。',
            )
          else
            Column(
              children: [
                for (var i = 0; i < items.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: c.divider),
                  _CallCleanRow(
                    call: items[i],
                    onTap: () => unawaited(
                      showMcpCallDetailSheet(context, ref, summary: items[i]),
                    ),
                  ),
                ],
              ],
            ),
        ],
      ),
    );
  }

  Widget _statusChip(
    QingyaPalette c, {
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.pill),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? c.primarySoft : c.surfaceSubtle,
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
          border: Border.all(
            color: selected
                ? c.primary.withValues(alpha: 0.32)
                : c.hairline,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            color: selected ? c.primary : c.textSecondary,
          ),
        ),
      ),
    );
  }
}

class _CallCleanRow extends StatelessWidget {
  const _CallCleanRow({
    required this.call,
    required this.onTap,
  });

  final MCPCallSummary call;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final dotColor = switch (call.status) {
      kMCPCallStatusOK => c.done,
      kMCPCallStatusBlocked => c.working,
      _ => c.confirm,
    };

    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.sm),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 11),
        child: Row(
          children: [
            McpStatusDot(color: dotColor),
            const SizedBox(width: 11),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    call.toolName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: qingyaMonoStyle(
                      size: 12.5,
                      weight: FontWeight.w600,
                      color: c.textPrimary,
                      tabular: false,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    call.errorSummary.isNotEmpty
                        ? call.errorSummary
                        : [
                            if (call.clientName.isNotEmpty) call.clientName,
                            if (call.machineName.isNotEmpty) call.machineName,
                            if (call.projectId.isNotEmpty) call.projectId,
                          ].join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: call.errorSummary.isNotEmpty
                          ? c.confirm
                          : c.textTertiary,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  formatDurationMs(call.durationMs),
                  style: qingyaMonoStyle(size: 11.5, color: c.textSecondary),
                ),
                const SizedBox(height: 2),
                Text(
                  formatRelativeTime(call.occurredAt),
                  style: TextStyle(fontSize: 11, color: c.textTertiary),
                ),
              ],
            ),
            const SizedBox(width: 4),
            Icon(Icons.chevron_right_rounded, size: 17, color: c.textTertiary),
          ],
        ),
      ),
    );
  }
}
