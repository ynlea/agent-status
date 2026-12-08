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
import 'mcp_tool_override_sheet.dart';

/// Tab 5：调用记录摘要、脱敏详情按需拉取、重放与桌面端快捷单工具试跑。
class McpCallsTab extends ConsumerStatefulWidget {
  const McpCallsTab({
    super.key,
    required this.state,
    required this.selectedMachineId,
  });

  final McpGatewayState state;
  final String? selectedMachineId;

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
    unawaited(ref.read(mcpGatewayRepositoryProvider.notifier).loadCalls(filter: next));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final desktopEdit = isMcpDesktopEditMode(context);
    final filter = widget.state.callsFilter;
    final page = widget.state.callsPage;
    final counts = page?.counts ?? const MCPCallStatusCounts();
    final items = page?.items ?? const <MCPCallSummary>[];
    final analytics = widget.state.analytics;

    // 从当前聚焦设备找到可用于快捷试跑的第一个工具
    final activeId = widget.selectedMachineId ??
        (widget.state.machines.isNotEmpty
            ? widget.state.machines.first.machineId
            : null);
    final detail = activeId != null ? widget.state.detailFor(activeId) : null;
    MCPUpstreamRuntime? sampleUpstream;
    MCPCatalogToolItem? sampleTool;
    if (detail != null) {
      for (final u in detail.upstreams) {
        if (u.tools.isNotEmpty) {
          sampleUpstream = u;
          sampleTool = u.tools.first;
          break;
        }
      }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (analytics != null && analytics.groups.isNotEmpty) ...[
          DashboardCard(
            title: '近 7 天热门工具调用分布',
            subtitle:
                '共 ${formatCompactInt(analytics.counts.all)} 次调用 · 错误率 ${(analytics.counts.errorRate * 100).toStringAsFixed(1)}% · 均耗 ${formatDurationMs(analytics.avgDurationMs)}',
            trailing: (desktopEdit &&
                    activeId != null &&
                    sampleUpstream != null &&
                    sampleTool != null)
                ? FilledButton.tonalIcon(
                    onPressed: () => unawaited(
                      showMcpToolOverrideAndTestSheet(
                        context,
                        ref,
                        machineId: activeId,
                        serviceId: sampleUpstream!.serviceId,
                        upstreamId: sampleUpstream.upstreamId,
                        tool: sampleTool!,
                        toolNameBudget: widget.state.settings.toolNameBudget,
                        existingOverrides:
                            widget.state.config?.toolOverrides ?? const [],
                      ),
                    ),
                    icon: const Icon(Icons.play_arrow_rounded, size: 16),
                    label: const Text('单工具试跑', style: TextStyle(fontSize: 12)),
                  )
                : null,
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final g in analytics.groups.take(6))
                  McpTagPill(
                    label:
                        '${g.displayLabel} · ${g.callCount}次 · ${formatDurationMs(g.avgDurationMs)}',
                    color: g.errorCount > 0 ? c.working : c.textPrimary,
                    background: g.errorCount > 0 ? c.workingSoft : c.surfaceSubtle,
                    mono: true,
                  ),
              ],
            ),
          ),
          const SizedBox(height: 14),
        ],
        DashboardCard(
          title: '网关调用记录（${items.length} / ${page?.total ?? items.length}）',
          subtitle: '中心仅存储脱敏紧凑摘要；点选任一条记录可按需拉取本机脱敏参数并触发重放',
          trailing: IconButton(
            tooltip: '刷新调用记录',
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
              // 搜索与设备筛选栏
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _searchCtrl,
                      onChanged: (val) {
                        _debounce?.cancel();
                        _debounce = Timer(const Duration(milliseconds: 280), () {
                          _applyFilter(filter.copyWith(keyword: val));
                        });
                      },
                      decoration: const InputDecoration(
                        prefixIcon: Icon(Icons.search_rounded, size: 18),
                        hintText: '搜索工具名、服务或错误关键词…',
                        isDense: true,
                      ),
                    ),
                  ),
                  if (widget.state.machines.length > 1) ...[
                    const SizedBox(width: 10),
                    SizedBox(
                      width: 150,
                      child: DropdownButtonFormField<String>(
                        isExpanded: true,
                        initialValue: widget.state.machines
                                .any((m) => m.machineId == filter.machineId)
                            ? filter.machineId
                            : '',
                        isDense: true,
                        decoration: const InputDecoration(
                          labelText: '设备',
                          isDense: true,
                        ),
                        items: [
                          const DropdownMenuItem(value: '', child: Text('全部设备')),
                          for (final m in widget.state.machines)
                            DropdownMenuItem(
                              value: m.machineId,
                              child: Text(
                                m.machineName,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                        ],
                        onChanged: (v) =>
                            _applyFilter(filter.copyWith(machineId: v ?? '')),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 10),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    _StatusFilterChip(
                      label: '全部 (${counts.all})',
                      selected: filter.status.isEmpty,
                      onTap: () => _applyFilter(filter.copyWith(status: '')),
                    ),
                    const SizedBox(width: 6),
                    _StatusFilterChip(
                      label: '成功 (${counts.ok})',
                      selected: filter.status == kMCPCallStatusOK,
                      onTap: () =>
                          _applyFilter(filter.copyWith(status: kMCPCallStatusOK)),
                    ),
                    const SizedBox(width: 6),
                    _StatusFilterChip(
                      label: '工具错误 (${counts.toolError})',
                      selected: filter.status == kMCPCallStatusToolError,
                      onTap: () => _applyFilter(
                        filter.copyWith(status: kMCPCallStatusToolError),
                      ),
                    ),
                    const SizedBox(width: 6),
                    _StatusFilterChip(
                      label: '失败 (${counts.failed})',
                      selected: filter.status == kMCPCallStatusFailed,
                      onTap: () => _applyFilter(
                        filter.copyWith(status: kMCPCallStatusFailed),
                      ),
                    ),
                    const SizedBox(width: 6),
                    _StatusFilterChip(
                      label: '拦截 (${counts.blocked})',
                      selected: filter.status == kMCPCallStatusBlocked,
                      onTap: () => _applyFilter(
                        filter.copyWith(status: kMCPCallStatusBlocked),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              if (items.isEmpty)
                const EmptyState(
                  compact: true,
                  icon: Icons.receipt_long_outlined,
                  title: '暂无符合条件的工具调用记录',
                  subtitle: '客户端经由本地网关调用工具后，摘要将实时上报至此',
                )
              else
                Column(
                  children: [
                    for (var i = 0; i < items.length; i++) ...[
                      if (i > 0) Divider(height: 16, color: c.divider),
                      _CallSummaryRow(
                        item: items[i],
                        onTap: () => unawaited(
                          showMcpCallDetailSheet(
                            context,
                            ref,
                            summary: items[i],
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _StatusFilterChip extends StatelessWidget {
  const _StatusFilterChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Material(
      color: selected ? c.textPrimary : c.surfaceSubtle,
      borderRadius: BorderRadius.circular(QingyaRadius.pill),
      child: InkWell(
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: selected ? c.card : c.textSecondary,
              fontFeatures: kTabularFigures,
            ),
          ),
        ),
      ),
    );
  }
}

class _CallSummaryRow extends StatelessWidget {
  const _CallSummaryRow({
    required this.item,
    required this.onTap,
  });

  final MCPCallSummary item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.sm),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                McpCallStatusPill(status: item.status),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    item.toolName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: qingyaMonoStyle(
                      size: 13,
                      weight: FontWeight.w600,
                      color: c.textPrimary,
                      tabular: false,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  formatDurationMs(item.durationMs),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.textSecondary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
                const SizedBox(width: 4),
                Icon(Icons.chevron_right_rounded, size: 16, color: c.textTertiary),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              [
                item.serviceId,
                if (item.machineName.isNotEmpty) item.machineName,
                if (item.clientName.isNotEmpty) item.clientName,
                if (item.projectId.isNotEmpty) '项目 ${item.projectId}',
                formatRelativeTime(item.occurredAt, empty: ''),
                if (item.hasDetail) '可查脱敏明细与重放',
              ].where((e) => e.isNotEmpty).join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, color: c.textTertiary),
            ),
            if (item.errorSummary.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                item.errorSummary,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, color: c.confirm),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
