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

/// Tab 3：工具调用记录（与调用记录页完全一致的 MetricStrip + FilterPill + 表格行节奏）。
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
    final wide = isMcpDesktopEditMode(context);
    final filter = widget.state.callsFilter;
    final page = widget.state.callsPage;
    final counts = page?.counts ?? const MCPCallStatusCounts();
    final items = page?.items ?? const <MCPCallSummary>[];
    final analytics = widget.state.analytics;
    final failedCount = counts.toolError + counts.failed + counts.blocked;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (analytics != null && analytics.counts.all > 0) ...[
          MetricStrip(
            items: [
              MetricStripItem(
                label: '近 7 天调用',
                value: formatCompactInt(analytics.counts.all),
                subtext: '全部接入设备',
              ),
              MetricStripItem(
                label: '成功率',
                value:
                    '${((1 - analytics.counts.errorRate) * 100).toStringAsFixed(1)}%',
                accent: analytics.counts.errorRate > 0.1 ? c.working : c.done,
                subtext: '${analytics.counts.errorTotal} 次异常',
              ),
              MetricStripItem(
                label: '平均耗时',
                value: formatDurationMs(analytics.avgDurationMs),
                subtext: '端到端响应',
              ),
              MetricStripItem(
                label: '最常用工具',
                value: analytics.groups.isNotEmpty
                    ? analytics.groups.first.displayLabel
                    : '—',
                subtext: analytics.groups.isNotEmpty
                    ? '${analytics.groups.first.callCount} 次调用'
                    : null,
              ),
            ],
          ),
          const SizedBox(height: 14),
        ],
        DashboardCard(
          title: '调用记录（${items.length} / ${page?.total ?? items.length}）',
          subtitle: '点选任意记录可按需拉取本机脱敏参数并触发重放',
          trailing: IconButton(
            tooltip: '刷新',
            visualDensity: VisualDensity.compact,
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
                    width: wide ? 260 : double.infinity,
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
                  FilterPill(
                    label: '全部',
                    count: counts.all,
                    selected: filter.status.isEmpty,
                    onTap: () => _applyFilter(filter.copyWith(status: '')),
                  ),
                  FilterPill(
                    label: '成功',
                    count: counts.ok,
                    dotColor: c.done,
                    selected: filter.status == kMCPCallStatusOK,
                    onTap: () =>
                        _applyFilter(filter.copyWith(status: kMCPCallStatusOK)),
                  ),
                  FilterPill(
                    label: '失败',
                    count: failedCount,
                    dotColor: c.confirm,
                    selected: filter.status == kMCPCallStatusToolError,
                    onTap: () => _applyFilter(
                      filter.copyWith(status: kMCPCallStatusToolError),
                    ),
                  ),
                  if (widget.machine != null)
                    FilterPill(
                      label: filter.machineId == widget.machine!.machineId
                          ? '仅 ${widget.machine!.machineName}'
                          : '只看当前设备',
                      dotColor: c.device,
                      selected: filter.machineId == widget.machine!.machineId,
                      onTap: () => _applyFilter(
                        filter.copyWith(
                          machineId:
                              filter.machineId == widget.machine!.machineId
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
              else ...[
                if (wide)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                    child: Row(
                      children: [
                        Expanded(
                          flex: 5,
                          child: Text(
                            '工具',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w500,
                              color: c.textTertiary,
                            ),
                          ),
                        ),
                        SizedBox(
                          width: 140,
                          child: Text(
                            '客户端与设备',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w500,
                              color: c.textTertiary,
                            ),
                          ),
                        ),
                        SizedBox(
                          width: 72,
                          child: Text(
                            '耗时',
                            textAlign: TextAlign.right,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w500,
                              color: c.textTertiary,
                            ),
                          ),
                        ),
                        SizedBox(
                          width: 84,
                          child: Text(
                            '时间',
                            textAlign: TextAlign.right,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w500,
                              color: c.textTertiary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 24),
                      ],
                    ),
                  ),
                if (wide) Divider(height: 1, color: c.divider),
                for (var i = 0; i < items.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: c.divider),
                  _CallCleanRow(
                    call: items[i],
                    wide: wide,
                    onTap: () => unawaited(
                      showMcpCallDetailSheet(context, ref, summary: items[i]),
                    ),
                  ),
                ],
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _CallCleanRow extends StatelessWidget {
  const _CallCleanRow({
    required this.call,
    required this.wide,
    required this.onTap,
  });

  final MCPCallSummary call;
  final bool wide;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final dotColor = switch (call.status) {
      kMCPCallStatusOK => c.done,
      kMCPCallStatusBlocked => c.working,
      _ => c.confirm,
    };

    if (wide) {
      return InkWell(
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 11),
          child: Row(
            children: [
              Expanded(
                flex: 5,
                child: Row(
                  children: [
                    McpStatusDot(color: dotColor),
                    const SizedBox(width: 10),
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
                          if (call.errorSummary.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              call.errorSummary,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11.5, color: c.confirm),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              SizedBox(
                width: 140,
                child: Text(
                  [
                    if (call.clientName.isNotEmpty) call.clientName,
                    if (call.machineName.isNotEmpty) call.machineName,
                  ].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: c.textSecondary),
                ),
              ),
              SizedBox(
                width: 72,
                child: Text(
                  formatDurationMs(call.durationMs),
                  textAlign: TextAlign.right,
                  style: qingyaMonoStyle(size: 12, color: c.textSecondary),
                ),
              ),
              SizedBox(
                width: 84,
                child: Text(
                  formatRelativeTime(call.occurredAt),
                  textAlign: TextAlign.right,
                  style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                ),
              ),
              const SizedBox(width: 6),
              Icon(Icons.chevron_right_rounded, size: 17, color: c.textTertiary),
            ],
          ),
        ),
      );
    }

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
