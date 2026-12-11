import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../data/repo/status_repository.dart';
import '../../../domain/formatters.dart';
import '../../../domain/mcp_models.dart';
import '../../../domain/mcp_service_catalog.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import '../common/dashboard_card.dart';
import '../common/glass_surface.dart';
import '../empty_state.dart';
import 'mcp_call_detail_sheet.dart';
import 'mcp_common_widgets.dart';

/// 构造调用日志时间范围分段切换器（与分析「调用记录」页完全同源）。
Widget buildMcpCallsRangeToggle(
  McpCallsFilter filter,
  ValueChanged<McpCallsRange> onChanged,
) {
  return SegmentedToggle<McpCallsRange>(
    compact: true,
    value: filter.range,
    options: const [
      (McpCallsRange.today, '今天'),
      (McpCallsRange.day1, '24h'),
      (McpCallsRange.day7, '7天'),
      (McpCallsRange.day30, '30天'),
      (McpCallsRange.all, '全部'),
    ],
    onChanged: onChanged,
  );
}

/// 弹出自定义日期范围选择器，供顶栏与筛选弹层复用。
Future<void> pickMcpCallsCustomRange(
  BuildContext context, {
  required McpCallsFilter filter,
  required ValueChanged<McpCallsFilter> onApply,
}) async {
  final now = DateTime.now();
  final from = await showDatePicker(
    context: context,
    initialDate: filter.customFrom ?? now.subtract(const Duration(days: 7)),
    firstDate: DateTime(2024),
    lastDate: now,
    helpText: '选择开始日期',
  );
  if (from == null || !context.mounted) return;
  final to = await showDatePicker(
    context: context,
    initialDate: filter.customTo ?? now,
    firstDate: from,
    lastDate: now,
    helpText: '选择结束日期',
  );
  if (to == null || !context.mounted) return;
  final label =
      '${from.month.toString().padLeft(2, '0')}-${from.day.toString().padLeft(2, '0')}'
      ' ~ ${to.month.toString().padLeft(2, '0')}-${to.day.toString().padLeft(2, '0')}';
  onApply(
    filter.copyWith(
      range: McpCallsRange.custom,
      customFrom: DateTime(from.year, from.month, from.day),
      customTo: DateTime(to.year, to.month, to.day, 23, 59, 59),
      customDateLabel: label,
    ),
  );
}

/// 弹出调用日志筛选面板（1:1 对齐分析「调用记录」页的筛选弹层结构；设备视角由顶栏右侧统一切换）。
Future<void> showMcpCallsFilterSheet(
  BuildContext context, {
  required McpGatewayState state,
  required McpCallsFilter filter,
  required ValueChanged<McpCallsFilter> onApply,
}) async {
  final serviceOptions = _collectServiceOptions(state);
  final clientOptions = _collectClientOptions(state, filter);
  final projects = state.config?.projects ?? const <MCPProject>[];
  final counts = state.callsPage?.counts ?? const MCPCallStatusCounts();

  var selStatus = filter.status;
  var selUpstream = filter.upstreamId;
  var selClient = filter.client;
  var selProject = filter.projectId;

  await showQingyaAdaptiveSheet<void>(
    context: context,
    desktopMaxWidth: 500,
    builder: (ctx) {
      return StatefulBuilder(
        builder: (ctx, setModalState) {
          final c = ctx.qingya;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 10, 14, 6),
                child: Row(
                  children: [
                    Text(
                      '筛选调用日志',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                    const Spacer(),
                    TextButton(
                      onPressed: () => setModalState(() {
                        selStatus = '';
                        selUpstream = '';
                        selClient = '';
                        selProject = '';
                      }),
                      child: const Text('重置'),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 6, 20, 12),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      OutlinedButton.icon(
                        onPressed: () {
                          Navigator.of(ctx).pop();
                          unawaited(
                            pickMcpCallsCustomRange(
                              context,
                              filter: filter,
                              onApply: onApply,
                            ),
                          );
                        },
                        icon: const Icon(Icons.date_range_rounded, size: 16),
                        label: Text(
                          filter.hasCustomDate
                              ? '自定义日期：${filter.customDateLabel ?? ''}'
                              : '选择自定义日期',
                        ),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        '状态',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: c.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          FilterPill(
                            label: '全部',
                            count: counts.all > 0 ? counts.all : null,
                            selected: selStatus.isEmpty,
                            onTap: () => setModalState(() => selStatus = ''),
                          ),
                          FilterPill(
                            label: '成功',
                            count: counts.ok > 0 ? counts.ok : null,
                            dotColor: c.done,
                            selected: selStatus == kMCPCallStatusOK,
                            onTap: () => setModalState(
                              () => selStatus = kMCPCallStatusOK,
                            ),
                          ),
                          FilterPill(
                            label: '工具报错',
                            count:
                                counts.toolError > 0 ? counts.toolError : null,
                            dotColor: c.confirm,
                            selected: selStatus == kMCPCallStatusToolError,
                            onTap: () => setModalState(
                              () => selStatus = kMCPCallStatusToolError,
                            ),
                          ),
                          FilterPill(
                            label: '调用失败',
                            count: counts.failed > 0 ? counts.failed : null,
                            dotColor: c.confirm,
                            selected: selStatus == kMCPCallStatusFailed,
                            onTap: () => setModalState(
                              () => selStatus = kMCPCallStatusFailed,
                            ),
                          ),
                          FilterPill(
                            label: '已拦截',
                            count: counts.blocked > 0 ? counts.blocked : null,
                            dotColor: c.working,
                            selected: selStatus == kMCPCallStatusBlocked,
                            onTap: () => setModalState(
                              () => selStatus = kMCPCallStatusBlocked,
                            ),
                          ),
                          if (counts.cancelled > 0 ||
                              selStatus == kMCPCallStatusCancelled)
                            FilterPill(
                              label: '已取消',
                              count: counts.cancelled > 0
                                  ? counts.cancelled
                                  : null,
                              dotColor: c.offline,
                              selected: selStatus == kMCPCallStatusCancelled,
                              onTap: () => setModalState(
                                () => selStatus = kMCPCallStatusCancelled,
                              ),
                            ),
                        ],
                      ),
                      if (clientOptions.isNotEmpty) ...[
                        const SizedBox(height: 16),
                        Text(
                          '代理 / 客户端',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: c.textSecondary,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            FilterPill(
                              label: '全部',
                              selected: selClient.isEmpty,
                              onTap: () => setModalState(() => selClient = ''),
                            ),
                            for (final entry in clientOptions.entries)
                              FilterPill(
                                label: entry.value,
                                selected: selClient == entry.key,
                                agent: mcpClientAgentSlug(
                                  entry.key,
                                  fallbackName: entry.value,
                                ),
                                dotColor: c.agentColor(
                                  mcpClientAgentSlug(
                                    entry.key,
                                    fallbackName: entry.value,
                                  ),
                                ),
                                onTap: () =>
                                    setModalState(() => selClient = entry.key),
                              ),
                          ],
                        ),
                      ],
                      if (serviceOptions.isNotEmpty) ...[
                        const SizedBox(height: 16),
                        Text(
                          '工具服务',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: c.textSecondary,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            FilterPill(
                              label: '全部',
                              selected: selUpstream.isEmpty,
                              onTap: () =>
                                  setModalState(() => selUpstream = ''),
                            ),
                            for (final entry in serviceOptions.entries.take(20))
                              FilterPill(
                                label: entry.value,
                                selected: selUpstream == entry.key,
                                onTap: () => setModalState(
                                  () => selUpstream = entry.key,
                                ),
                              ),
                          ],
                        ),
                      ],
                      if (projects.isNotEmpty) ...[
                        const SizedBox(height: 16),
                        Text(
                          '项目',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: c.textSecondary,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            FilterPill(
                              label: '全部',
                              selected: selProject.isEmpty,
                              onTap: () => setModalState(() => selProject = ''),
                            ),
                            for (final p in projects)
                              FilterPill(
                                label: p.name.isNotEmpty ? p.name : p.id,
                                selected: selProject == p.id,
                                dotColor: parseMcpHexColor(p.color) ?? c.done,
                                onTap: () =>
                                    setModalState(() => selProject = p.id),
                              ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 18),
                child: FilledButton(
                  onPressed: () {
                    Navigator.of(ctx).pop();
                    onApply(
                      filter.copyWith(
                        status: selStatus,
                        upstreamId: selUpstream,
                        client: selClient,
                        projectId: selProject,
                      ),
                    );
                  },
                  child: const Text('应用'),
                ),
              ),
            ],
          );
        },
      );
    },
  );
}

/// 确认清空调用日志（按当前选中设备或全部设备）。
Future<void> confirmClearMcpCalls(
  BuildContext context,
  WidgetRef ref,
  McpGatewayState state, {
  MCPMachineOverviewItem? machine,
}) async {
  final filter = state.callsFilter;
  final machines = collectKnownMcpMachines(
    state,
    allowedMachineIds:
        ref.read(statusRepositoryProvider).authoritativeMachineIds,
  );
  final targetMachine = machine ??
      (filter.machineId.isEmpty
          ? null
          : machines
              .where((m) => m.machineId == filter.machineId)
              .firstOrNull);
  final scopeLabel = targetMachine != null
      ? '设备「${targetMachine.machineName}」的'
      : '全部设备的';
  final ok = await showMcpConfirmDialog(
    context,
    title: '清空调用日志',
    message: '确定清空$scopeLabel工具调用摘要记录吗？此操作不会影响网关配置，但历史记录清空后无法恢复。',
    confirmLabel: '确认清空',
  );
  if (!ok || !context.mounted) return;
  final deleted = await ref
      .read(mcpGatewayRepositoryProvider.notifier)
      .clearCalls(machineId: targetMachine?.machineId);
  if (!context.mounted) return;
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: Text(deleted > 0 ? '已清理 $deleted 条调用日志' : '调用日志已清空'),
      ),
    );
}

Map<String, String> _collectServiceOptions(McpGatewayState state) {
  final map = <String, String>{};
  for (final u in state.config?.upstreams ?? const <MCPUpstreamTemplate>[]) {
    map[u.id] = u.displayTitle;
  }
  for (final p in state.config?.projects ?? const <MCPProject>[]) {
    for (final u in p.upstreams) {
      map.putIfAbsent(u.id, () => u.displayTitle);
    }
  }
  for (final d in state.machineDetails.values) {
    for (final u in d.override.localUpstreams) {
      map.putIfAbsent(u.id, () => u.displayTitle);
    }
  }
  for (final it in state.callsPage?.items ?? const <MCPCallSummary>[]) {
    if (it.upstreamId.isNotEmpty) {
      map.putIfAbsent(it.upstreamId, () => it.upstreamId);
    }
  }
  return map;
}

Map<String, String> _collectClientOptions(
  McpGatewayState state,
  McpCallsFilter filter,
) {
  final map = <String, String>{};
  for (final it in state.callsPage?.items ?? const <MCPCallSummary>[]) {
    final key = it.clientKind.isNotEmpty ? it.clientKind : it.clientName;
    if (key.isNotEmpty) {
      final slug = mcpClientAgentSlug(it.clientKind, fallbackName: it.clientName);
      map.putIfAbsent(
        key,
        () => slug != 'unknown'
            ? agentDisplayName(slug, emptyFallback: it.clientName)
            : (it.clientName.isNotEmpty
                ? it.clientName
                : mcpClientDisplayName(it.clientKind)),
      );
    }
  }
  for (final d in state.machineDetails.values) {
    for (final cs in d.clientStatuses) {
      if (cs.configured || cs.installed) {
        map.putIfAbsent(cs.client, () => cs.title);
      }
    }
  }
  if (filter.client.isNotEmpty) {
    map.putIfAbsent(
      filter.client,
      () => mcpClientDisplayName(filter.client),
    );
  }
  return map;
}

/// Tab 4（调用日志）：1:1 对齐分析「调用记录」页（RequestRecordsPage）：
/// - 顶栏（由网关壳层承载）呈现时间范围分段 + 筛选弹层 + 清空与刷新
/// - 主体自上而下：42px 搜索栏 -> 已选筛选 InputChip 条 -> 4 格 MetricStrip + CompactPerfStrip
/// - 宽屏（>=1120）采用与调用记录页同列序的 40px 浅底表头数据表，以下切为精致卡片流
class McpCallsTab extends ConsumerStatefulWidget {
  const McpCallsTab({
    super.key,
    required this.state,
    this.machine,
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
  void initState() {
    super.initState();
    _searchCtrl.text = widget.state.callsFilter.keyword;
  }

  @override
  void didUpdateWidget(covariant McpCallsTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextKw = widget.state.callsFilter.keyword;
    if (oldWidget.state.callsFilter.keyword != nextKw &&
        _searchCtrl.text != nextKw) {
      _searchCtrl.value = TextEditingValue(
        text: nextKw,
        selection: TextSelection.collapsed(offset: nextKw.length),
      );
    }
  }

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
    final screenW = MediaQuery.sizeOf(context).width;
    final wide = viewportOf(context) != QingyaViewport.compact;
    final useTable = screenW >= 1120;
    final wsConnected =
        ref.watch(statusRepositoryProvider.select((s) => s.connected));

    final filter = widget.state.callsFilter;
    final page = widget.state.callsPage;
    final counts = page?.counts ?? const MCPCallStatusCounts();
    final items = page?.items ?? const <MCPCallSummary>[];
    final analytics = widget.state.analytics;
    final serviceOptions = _collectServiceOptions(widget.state);
    final clientOptions = _collectClientOptions(widget.state, filter);
    final projectsById = <String, MCPProject>{
      for (final p in widget.state.config?.projects ?? const <MCPProject>[])
        p.id: p,
    };

    final totalCount = page?.total ?? items.length;
    final hasAnyChip = filter.status.isNotEmpty ||
        filter.upstreamId.isNotEmpty ||
        filter.client.isNotEmpty ||
        filter.projectId.isNotEmpty ||
        filter.hasCustomDate;

    final statCounts =
        (analytics != null && analytics.counts.all > 0) ? analytics.counts : counts;
    final showMetrics = statCounts.all > 0 || totalCount > 0;
    final successRate = statCounts.all > 0
        ? ((statCounts.all - statCounts.errorTotal) / statCounts.all)
            .clamp(0.0, 1.0)
        : 1.0;
    final errorRate = 1.0 - successRate;
    final avgMs = analytics != null && analytics.avgDurationMs > 0
        ? analytics.avgDurationMs
        : (items.isNotEmpty
            ? (items.fold<int>(0, (s, e) => s + e.durationMs) / items.length)
                .round()
            : 0);
    final topGroup =
        (analytics != null && analytics.groups.isNotEmpty)
            ? analytics.groups.first
            : null;
    final loadedPayloadBytes = items.fold<int>(
      0,
      (sum, it) => sum + it.requestBytes + it.responseBytes,
    );

    final rangeToggle = buildMcpCallsRangeToggle(
      filter,
      (r) => _applyFilter(filter.copyWith(range: r, clearCustomDate: true)),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 手机端：时间范围分段 + 筛选弹层按钮（对齐调用记录页窄屏顶部工具条）
        if (!wide) ...[
          Row(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: rangeToggle,
                ),
              ),
              const SizedBox(width: 8),
              QingyaHeaderIconButton(
                icon: Icons.filter_list_rounded,
                tooltip: '筛选',
                badgeDot: filter.extraFilterCount > 0,
                badgeColor: c.primary,
                onTap: () => unawaited(
                  showMcpCallsFilterSheet(
                    context,
                    state: widget.state,
                    filter: filter,
                    onApply: _applyFilter,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
        ],

        // 38px 轻芽圆角搜索栏 + 实时同步脉搏与重置按钮（与调用记录页 1:1 对齐）
        Row(
          children: [
            Expanded(
              child: SizedBox(
                height: 38,
                child: TextField(
                  controller: _searchCtrl,
                  style: TextStyle(fontSize: 13, color: c.textPrimary),
                  decoration: InputDecoration(
                    hintText: '搜索工具名、服务、设备或报错',
                    hintStyle: TextStyle(fontSize: 13, color: c.textTertiary),
                    filled: true,
                    fillColor: c.card,
                    prefixIcon: Icon(
                      Icons.search_rounded,
                      size: 17,
                      color: c.textTertiary,
                    ),
                    suffixIcon: _searchCtrl.text.isEmpty
                        ? null
                        : IconButton(
                            onPressed: () {
                              _searchCtrl.clear();
                              setState(() {});
                              _applyFilter(filter.copyWith(keyword: ''));
                            },
                            icon: Icon(
                              Icons.close_rounded,
                              size: 15,
                              color: c.textTertiary,
                            ),
                          ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(QingyaRadius.md),
                      borderSide: BorderSide(color: c.hairline),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(QingyaRadius.md),
                      borderSide: BorderSide(
                        color: c.primary.withValues(alpha: 0.72),
                        width: 1.2,
                      ),
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                  ),
                  onChanged: (v) {
                    setState(() {});
                    _debounce?.cancel();
                    _debounce = Timer(const Duration(milliseconds: 240), () {
                      if (!mounted) return;
                      _applyFilter(filter.copyWith(keyword: v.trim()));
                    });
                  },
                ),
              ),
            ),
            if (wide && wsConnected && !filter.hasCustomDate) ...[
              const SizedBox(width: 12),
              Container(
                height: 38,
                padding: const EdgeInsets.symmetric(horizontal: 11),
                decoration: BoxDecoration(
                  color: c.card,
                  borderRadius: BorderRadius.circular(QingyaRadius.md),
                  border: Border.all(color: c.hairline),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    QingyaBreathingDot(
                      color: c.done,
                      size: 6.5,
                      breathing: true,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '实时同步',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: c.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
            if (filter.hasAny) ...[
              const SizedBox(width: 8),
              InkWell(
                borderRadius: BorderRadius.circular(QingyaRadius.md),
                onTap: () {
                  _searchCtrl.clear();
                  setState(() {});
                  _applyFilter(
                    McpCallsFilter(
                      machineId: widget.machine?.machineId ?? filter.machineId,
                    ),
                  );
                },
                child: Container(
                  height: 38,
                  padding: const EdgeInsets.symmetric(horizontal: 11),
                  decoration: BoxDecoration(
                    color: c.surfaceSubtle,
                    borderRadius: BorderRadius.circular(QingyaRadius.md),
                    border: Border.all(color: c.hairline),
                  ),
                  alignment: Alignment.center,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.close_rounded,
                        size: 13.5,
                        color: c.textSecondary,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '重置',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: c.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),

        // 已启用筛选条件的轻芽柔色胶囊摘要条（与调用记录页完全一致）
        if (hasAnyChip) ...[
          const SizedBox(height: 10),
          Wrap(
            spacing: 7,
            runSpacing: 7,
            children: [
              if (filter.status.isNotEmpty)
                _McpFilterPill(
                  label: mcpCallStatusLabel(filter.status),
                  onRemove: () => _applyFilter(filter.copyWith(status: '')),
                ),
              if (filter.client.isNotEmpty)
                _McpFilterPill(
                  label: clientOptions[filter.client] ??
                      mcpClientDisplayName(filter.client),
                  onRemove: () => _applyFilter(filter.copyWith(client: '')),
                ),
              if (filter.upstreamId.isNotEmpty)
                _McpFilterPill(
                  label: serviceOptions[filter.upstreamId] ?? filter.upstreamId,
                  onRemove: () =>
                      _applyFilter(filter.copyWith(upstreamId: '')),
                ),
              if (filter.projectId.isNotEmpty)
                _McpFilterPill(
                  label: projectsById[filter.projectId]?.name.isNotEmpty == true
                      ? projectsById[filter.projectId]!.name
                      : filter.projectId,
                  onRemove: () =>
                      _applyFilter(filter.copyWith(projectId: '')),
                ),
              if (filter.hasCustomDate)
                _McpFilterPill(
                  label: filter.customDateLabel ?? '自定义日期',
                  onRemove: () => _applyFilter(
                    filter.copyWith(
                      range: McpCallsRange.day7,
                      clearCustomDate: true,
                    ),
                  ),
                ),
            ],
          ),
        ],

        // 手机端总数与实时同步状态行（对齐调用记录页）
        if (!wide) ...[
          const SizedBox(height: 10),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Row(
              children: [
                Text(
                  '共 ${formatCompactInt(totalCount)} 条记录',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    fontFeatures: kTabularFigures,
                    color: c.textTertiary,
                  ),
                ),
                if (wsConnected && !filter.hasCustomDate) ...[
                  const SizedBox(width: 8),
                  QingyaBreathingDot(
                    color: c.done,
                    size: 6,
                    breathing: true,
                  ),
                  const SizedBox(width: 5),
                  Text(
                    '实时同步',
                    style: TextStyle(fontSize: 12, color: c.textTertiary),
                  ),
                ],
              ],
            ),
          ),
        ],

        // 4 格主指标带 + 4 格紧凑次级指标条（1:1 对齐调用记录页指标结构）
        if (showMetrics) ...[
          const SizedBox(height: 14),
          MetricStrip(
            items: [
              MetricStripItem(
                label: '调用次数',
                value: formatCompactInt(
                  statCounts.all > 0 ? statCounts.all : totalCount,
                ),
                accent: c.agentPi,
              ),
              MetricStripItem(
                label: '成功率',
                value: '${(successRate * 100).toStringAsFixed(1)}%',
                accent: errorRate > 0.1 ? c.working : c.done,
                progress: successRate,
                subtext: '${statCounts.errorTotal} 次异常',
              ),
              MetricStripItem(
                label: '平均耗时',
                value: formatDurationMs(avgMs),
                accent: c.primary,
                subtext: '端到端响应',
              ),
              MetricStripItem(
                label: '最常用工具',
                value: topGroup != null ? topGroup.displayLabel : '—',
                accent: c.agentClaude,
                subtext: topGroup != null ? '${topGroup.callCount} 次调用' : null,
              ),
            ],
          ),
          const SizedBox(height: 8),
          CompactPerfStrip(
            items: [
              CompactPerfItem(
                label: '成功',
                value: formatCompactInt(statCounts.ok),
                accent: c.done,
                valueColor: statCounts.ok > 0 ? c.done : null,
              ),
              CompactPerfItem(
                label: '异常',
                value: formatCompactInt(
                  statCounts.toolError + statCounts.failed,
                ),
                accent: c.confirm,
                valueColor: (statCounts.toolError + statCounts.failed) > 0
                    ? c.confirm
                    : null,
              ),
              CompactPerfItem(
                label: '已拦截',
                value: formatCompactInt(statCounts.blocked),
                accent: c.working,
                valueColor: statCounts.blocked > 0 ? c.working : null,
              ),
              CompactPerfItem(
                label: '载荷流量',
                value: loadedPayloadBytes > 0
                    ? formatMemoryBytes(loadedPayloadBytes)
                    : '—',
                accent: c.primary,
                hint: items.isNotEmpty ? '已载入 ${items.length} 条' : null,
              ),
            ],
          ),
        ],

        const SizedBox(height: 14),

        // 调用记录主体：宽屏（>=1120）对齐调用记录页列序的数据表 / 中窄屏独立卡片
        if (items.isEmpty)
          DashboardCard(
            child: EmptyState(
              compact: true,
              icon: filter.hasAny
                  ? Icons.search_off_rounded
                  : Icons.receipt_long_rounded,
              title: filter.hasAny ? '没有匹配的调用日志' : '这段时间暂无调用日志',
              subtitle: filter.hasAny
                  ? '可以清空筛选条件或切换时间范围查看全部记录。'
                  : '代理通过网关调用工具后，记录会自动出现在这里。',
            ),
          )
        else if (useTable)
          McpDataTableCard(
            header: const Row(
              children: [
                SizedBox(width: 88, child: McpTableHeadCell(label: '时间')),
                SizedBox(width: 10),
                SizedBox(
                  width: 148,
                  child: McpTableHeadCell(label: '代理 / 设备'),
                ),
                SizedBox(width: 10),
                Expanded(flex: 4, child: McpTableHeadCell(label: '工具与服务')),
                SizedBox(width: 10),
                Expanded(flex: 2, child: McpTableHeadCell(label: '项目')),
                SizedBox(width: 10),
                SizedBox(width: 84, child: McpTableHeadCell(label: '状态')),
                SizedBox(width: 10),
                SizedBox(
                  width: 104,
                  child: McpTableHeadCell(label: '载荷', alignEnd: true),
                ),
                SizedBox(width: 10),
                SizedBox(
                  width: 72,
                  child: McpTableHeadCell(label: '耗时', alignEnd: true),
                ),
                SizedBox(width: 24),
              ],
            ),
            rows: [
              for (var i = 0; i < items.length; i++)
                QingyaEntrance(
                  key: ValueKey('mcp-call-row-${items[i].callId}'),
                  index: i,
                  offsetY: 6,
                  child: _CallTableRow(
                    call: items[i],
                    projectName: projectsById[items[i].projectId]?.name ?? '',
                    onTap: () => unawaited(
                      showMcpCallDetailSheet(context, ref, summary: items[i]),
                    ),
                  ),
                ),
            ],
          )
        else
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < items.length; i++) ...[
                if (i > 0) const SizedBox(height: 10),
                QingyaEntrance(
                  key: ValueKey('mcp-call-card-${items[i].callId}'),
                  index: i,
                  child: _CompactCallCard(
                    call: items[i],
                    onTap: () => unawaited(
                      showMcpCallDetailSheet(context, ref, summary: items[i]),
                    ),
                  ),
                ),
              ],
            ],
          ),

        if (items.isNotEmpty) ...[
          const SizedBox(height: 18),
          Center(
            child: widget.state.callsLoading
                ? const Padding(
                    padding: EdgeInsets.all(8),
                    child: SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                : page?.hasMore == true
                    ? OutlinedButton(
                        onPressed: () => unawaited(
                          ref
                              .read(mcpGatewayRepositoryProvider.notifier)
                              .loadMoreCalls(),
                        ),
                        child: Text(
                          '加载更多 (${items.length}/${formatCompactInt(totalCount)})',
                        ),
                      )
                    : Text(
                        '共 ${formatCompactInt(totalCount)} 条记录',
                        style: TextStyle(fontSize: 12, color: c.textTertiary),
                      ),
          ),
        ],
      ],
    );
  }
}

class _CallTableRow extends StatelessWidget {
  const _CallTableRow({
    required this.call,
    required this.projectName,
    required this.onTap,
  });

  final MCPCallSummary call;
  final String projectName;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final agentSlug = mcpClientAgentSlug(
      call.clientKind,
      fallbackName: call.clientName,
    );
    final durationColor = call.durationMs >= 1500
        ? c.working
        : (call.durationMs > 0 && call.durationMs < 300
            ? c.done
            : c.textSecondary);
    final totalBytes = call.requestBytes + call.responseBytes;
    final bytesHint = totalBytes > 0
        ? '${formatMemoryBytes(call.requestBytes, empty: '0B')} → ${formatMemoryBytes(call.responseBytes, empty: '0B')}'
        : '—';
    final projDisplay = call.projectId.isEmpty
        ? '全局'
        : (projectName.trim().isNotEmpty ? projectName.trim() : call.projectId);
    final at = call.occurredAt?.toLocal();
    final dateSub = at == null
        ? '—'
        : '${at.month.toString().padLeft(2, '0')}-${at.day.toString().padLeft(2, '0')}';

    return Material(
      color: Colors.transparent,
      child: InkWell(
        hoverColor: c.surfaceSubtle.withValues(alpha: 0.55),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
          child: Row(
            children: [
              // 1. 时间（具体时间 HH:mm:ss + MM-DD，1:1 对齐分析调用记录页）
              SizedBox(
                width: 88,
                child: Tooltip(
                  message: formatDateTimeCompact(
                    call.occurredAt,
                    includeYear: true,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        formatClockTimeWithSeconds(call.occurredAt),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: qingyaMonoStyle(
                          size: 12,
                          weight: FontWeight.w500,
                          color: c.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        dateSub,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          fontFeatures: kTabularFigures,
                          color: c.textTertiary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 10),
              // 2. 代理 / 设备
              SizedBox(
                width: 148,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    AgentBadge(agent: agentSlug, compact: true),
                    if (call.machineName.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        call.machineName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 10),
              // 3. 工具与服务
              Expanded(
                flex: 4,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        if (call.upstreamId.isNotEmpty) ...[
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1.5,
                            ),
                            decoration: BoxDecoration(
                              color: c.surfaceSubtle,
                              borderRadius:
                                  BorderRadius.circular(QingyaRadius.xs),
                            ),
                            child: Text(
                              call.upstreamId,
                              style: qingyaMonoStyle(
                                size: 10.5,
                                color: c.textSecondary,
                                tabular: false,
                              ),
                            ),
                          ),
                          const SizedBox(width: 7),
                        ],
                        Expanded(
                          child: Text(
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
                        ),
                      ],
                    ),
                    if (call.errorSummary.isNotEmpty) ...[
                      const SizedBox(height: 3),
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
              const SizedBox(width: 10),
              // 4. 项目 / 作用域
              Expanded(
                flex: 2,
                child: Text(
                  projDisplay,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: call.projectId.isEmpty
                        ? c.textTertiary
                        : c.textSecondary,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              // 5. 状态
              SizedBox(
                width: 84,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: McpCallStatusPill(status: call.status),
                ),
              ),
              const SizedBox(width: 10),
              // 6. 载荷
              SizedBox(
                width: 104,
                child: Text(
                  bytesHint,
                  textAlign: TextAlign.right,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: qingyaMonoStyle(size: 11, color: c.textTertiary),
                ),
              ),
              const SizedBox(width: 10),
              // 7. 耗时
              SizedBox(
                width: 72,
                child: Text(
                  formatDurationMs(call.durationMs),
                  textAlign: TextAlign.right,
                  style: qingyaMonoStyle(
                    size: 12,
                    weight: FontWeight.w600,
                    color: durationColor,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Icon(
                Icons.chevron_right_rounded,
                size: 17,
                color: c.textTertiary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CompactCallCard extends StatelessWidget {
  const _CompactCallCard({
    required this.call,
    required this.onTap,
  });

  final MCPCallSummary call;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final agentSlug = mcpClientAgentSlug(
      call.clientKind,
      fallbackName: call.clientName,
    );
    final durationColor = call.durationMs >= 1500
        ? c.working
        : (call.durationMs > 0 && call.durationMs < 300
            ? c.done
            : c.textSecondary);
    final totalBytes = call.requestBytes + call.responseBytes;
    final bytesHint = totalBytes > 0
        ? '${formatMemoryBytes(call.requestBytes, empty: '0B')} → ${formatMemoryBytes(call.responseBytes, empty: '0B')}'
        : '';

    final isErr = call.status == kMCPCallStatusFailed ||
        call.status == kMCPCallStatusToolError;
    final topAccent = isErr
        ? c.confirm
        : (call.status == kMCPCallStatusBlocked
            ? c.working
            : c.done.withValues(alpha: 0.45));

    return QingyaTapScale(
      onTap: onTap,
      child: Container(
        decoration: BoxDecoration(
          color: isErr
              ? Color.lerp(c.card, c.confirm, c.isDark ? 0.055 : 0.022)
              : c.card,
          borderRadius: BorderRadius.circular(QingyaRadius.md),
          border: Border.all(
            color: isErr ? c.confirm.withValues(alpha: 0.30) : c.hairline,
          ),
          boxShadow: c.cardShadow,
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            hoverColor: c.surfaceSubtle.withValues(alpha: 0.45),
            onTap: onTap,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  height: isErr ? 2.2 : 1.6,
                  child: ColoredBox(color: topAccent),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 11, 12, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              call.toolName,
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
                          McpCallStatusPill(status: call.status),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          AgentBadge(agent: agentSlug, compact: true),
                          if (call.machineName.isNotEmpty) ...[
                            Padding(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 6),
                              child: Text(
                                '·',
                                style: TextStyle(color: c.textTertiary),
                              ),
                            ),
                            Expanded(
                              child: Text(
                                [
                                  call.machineName,
                                  if (call.upstreamId.isNotEmpty)
                                    call.upstreamId,
                                ].join(' · '),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: c.textSecondary,
                                ),
                              ),
                            ),
                          ] else
                            const Spacer(),
                          const SizedBox(width: 8),
                          Text(
                            formatDateTimeCompact(call.occurredAt),
                            style: qingyaMonoStyle(
                              size: 11,
                              color: c.textTertiary,
                            ),
                          ),
                        ],
                      ),
                      if (call.errorSummary.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Text(
                          call.errorSummary,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.5, color: c.confirm),
                        ),
                      ],
                      const SizedBox(height: 8),
                      const QingyaDashedDivider(),
                      const SizedBox(height: 7),
                      Row(
                        children: [
                          Text(
                            formatDurationMs(call.durationMs),
                            style: qingyaMonoStyle(
                              size: 11.5,
                              weight: FontWeight.w600,
                              color: durationColor,
                            ),
                          ),
                          if (bytesHint.isNotEmpty) ...[
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                bytesHint,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: qingyaMonoStyle(
                                  size: 10.5,
                                  color: c.textTertiary,
                                ),
                              ),
                            ),
                          ] else
                            const Spacer(),
                          Icon(
                            Icons.chevron_right_rounded,
                            size: 16,
                            color: c.textTertiary,
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _McpFilterPill extends StatelessWidget {
  const _McpFilterPill({
    required this.label,
    required this.onRemove,
  });

  final String label;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 4, 6, 4),
      decoration: BoxDecoration(
        color: c.primarySoft.withValues(alpha: c.isDark ? 0.45 : 0.72),
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
        border: Border.all(
          color: c.primary.withValues(alpha: c.isDark ? 0.34 : 0.22),
          width: 0.7,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 180),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: c.primary,
              ),
            ),
          ),
          const SizedBox(width: 4),
          InkWell(
            borderRadius: BorderRadius.circular(QingyaRadius.pill),
            onTap: onRemove,
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: Icon(
                Icons.close_rounded,
                size: 13,
                color: c.primary.withValues(alpha: 0.85),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
