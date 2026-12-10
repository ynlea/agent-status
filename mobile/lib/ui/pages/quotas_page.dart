import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/repo/quota_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../domain/agent_meta.dart';
import '../../domain/models.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/agent_icon.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/skeleton.dart';
import '../widgets/common/smooth_scroll.dart';
import '../widgets/empty_state.dart';
import '../widgets/quota_section.dart';

enum _QuotaQuickFilter { all, attention }

/// 独立的订阅额度中心页：
/// - 桌面端在侧栏「订阅额度」直达；手机端从顶栏快捷按钮或预警条进入（不占用底栏 4 项）
/// - 去掉厚重外框套内框，以无框轻芽脉搏栏 + 独立悬浮卡片网格呈现，底部按需折叠展示未登录诊断
class QuotasPage extends ConsumerStatefulWidget {
  const QuotasPage({super.key});

  @override
  ConsumerState<QuotasPage> createState() => _QuotasPageState();
}

class _QuotasPageState extends ConsumerState<QuotasPage> {
  final _scrollCtrl = QingyaScrollController();
  Timer? _clockTimer;
  DateTime _now = DateTime.now();
  String _selectedMachineId = '';
  _QuotaQuickFilter _filter = _QuotaQuickFilter.all;
  bool _showDiagnostics = false;

  @override
  void initState() {
    super.initState();
    _clockTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted && ShellBranchScope.isVisibleNow(context)) {
        setState(() => _now = DateTime.now());
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final st = ref.read(quotaRepositoryProvider);
      if (!st.initialized && !st.loading) {
        unawaited(ref.read(quotaRepositoryProvider.notifier).refresh());
      }
    });
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    _clockTimer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    await ref.read(quotaRepositoryProvider.notifier).refresh();
  }

  @override
  Widget build(BuildContext context) {
    return ShellFreezeConsumer(builder: _buildContent);
  }

  Widget _buildContent(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final wide = isWideLayout(context);
    final quotaState = ref.watch(quotaRepositoryProvider);
    ref.watch(statusRepositoryProvider.select((s) => s.machineNamesSignature));
    final machines = ref.read(statusRepositoryProvider).machines;

    // 收集设备名称映射，方便筛选条和诊断区展示设备名。
    final machineNameMap = <String, String>{};
    for (final m in machines) {
      machineNameMap[m.machineId] =
          m.machineName.trim().isNotEmpty ? m.machineName.trim() : m.machineId;
    }
    for (final q in quotaState.quotas) {
      if (q.machineName.trim().isNotEmpty) {
        machineNameMap.putIfAbsent(q.machineId, () => q.machineName.trim());
      }
    }

    // 所有有额度或有诊断数据的设备列表（供筛选切换）。
    final machineIds = <String>{
      for (final q in quotaState.quotas) q.machineId,
      ...quotaState.diagnostics.keys,
    }.toList()
      ..sort((a, b) => (machineNameMap[a] ?? a).compareTo(machineNameMap[b] ?? b));

    final activeMachine =
        machineIds.contains(_selectedMachineId) ? _selectedMachineId : '';

    final filteredQuotas = activeMachine.isEmpty
        ? quotaState.quotas
        : quotaState.quotas
            .where((q) => q.machineId == activeMachine)
            .toList();
    final mergedList = mergeQuotasForDisplay(filteredQuotas);

    bool needsAttention(MergedAgentQuota m) {
      final s = m.primary;
      if (s.isAuthExpired || s.isRateLimited || !s.isHealthy) return true;
      for (final b in s.buckets) {
        final r = b.effectiveRemainingPct;
        if (r != null && r < 35) return true;
      }
      return false;
    }

    var criticalCount = 0;
    var attentionCount = 0;
    for (final m in mergedList) {
      final s = m.primary;
      final isCrit = s.isAuthExpired ||
          s.isRateLimited ||
          s.buckets.any((b) => (b.effectiveRemainingPct ?? 100) < 15);
      if (isCrit) criticalCount++;
      if (needsAttention(m)) attentionCount++;
    }
    final healthyCount = mergedList.length - attentionCount;
    final effectiveFilter = (attentionCount == 0 || mergedList.length < 2)
        ? _QuotaQuickFilter.all
        : _filter;
    final visibleList = effectiveFilter == _QuotaQuickFilter.attention
        ? mergedList.where(needsAttention).toList()
        : mergedList;

    // 汇总未登录但已安装（或已禁用）的诊断项，便于按需排查。
    final diagGroups = <({String machineId, String machineName, List<QuotaDiagnostic> items})>[];
    for (final mid in machineIds) {
      if (activeMachine.isNotEmpty && mid != activeMachine) continue;
      final raw = quotaState.diagnostics[mid] ?? const <QuotaDiagnostic>[];
      final interesting =
          raw.where((d) => !d.loggedIn && (d.installed || d.disabled)).toList();
      if (interesting.isNotEmpty) {
        diagGroups.add((
          machineId: mid,
          machineName: machineNameMap[mid] ?? mid,
          items: interesting,
        ));
      }
    }

    final hPad = qingyaHorizontalPadding(context);
    final listContent = LayoutBuilder(
      builder: (context, constraints) {
        final maxW = (constraints.maxWidth - hPad * 2)
            .clamp(0.0, kQingyaFluidMaxWidth);
        final rawCols = maxW >= 1840
            ? 5
            : (maxW >= 1340
                ? 4
                : (maxW >= 900 ? 3 : (maxW >= 560 ? 2 : 1)));
        final cols = (visibleList.length >= 2 && visibleList.length < rawCols)
            ? visibleList.length
            : rawCols;
        const gap = 12.0;
        final rowCount = cols == 1
            ? visibleList.length
            : (visibleList.length + cols - 1) ~/ cols;

        return CustomScrollView(
          controller: _scrollCtrl,
          physics: qingyaScrollPhysics(alwaysScrollable: true),
          cacheExtent: kQingyaScrollCacheExtent,
          slivers: [
            SliverPadding(
              padding: EdgeInsets.fromLTRB(hPad, 16, hPad, 0),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (quotaState.error != null &&
                        quotaState.error!.isNotEmpty) ...[
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                        margin: const EdgeInsets.only(bottom: 14),
                        decoration: BoxDecoration(
                          color: c.confirmSoft,
                          borderRadius: BorderRadius.circular(QingyaRadius.md),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.error_outline_rounded,
                              size: 16,
                              color: c.confirm,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                '拉取额度失败：${quotaState.error}',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: c.confirm,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    if (machineIds.length > 1) ...[
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            _MachineFilterChip(
                              label: '全部设备',
                              selected: activeMachine.isEmpty,
                              onTap: () =>
                                  setState(() => _selectedMachineId = ''),
                            ),
                            for (final mid in machineIds) ...[
                              const SizedBox(width: 8),
                              _MachineFilterChip(
                                label: machineNameMap[mid] ?? mid,
                                selected: activeMachine == mid,
                                onTap: () =>
                                    setState(() => _selectedMachineId = mid),
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],
                    if (mergedList.isNotEmpty) ...[
                      _QuotaPulseBar(
                        totalCount: mergedList.length,
                        healthyCount: healthyCount,
                        attentionCount: attentionCount,
                        criticalCount: criticalCount,
                        filter: effectiveFilter,
                        showFilter: attentionCount > 0 && mergedList.length >= 2,
                        onFilterChanged: (next) =>
                            setState(() => _filter = next),
                      ),
                      const SizedBox(height: 12),
                    ],
                  ],
                ),
              ),
            ),
            if (mergedList.isEmpty && quotaState.loading)
              SliverPadding(
                padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 36),
                sliver: const SliverToBoxAdapter(
                  child: KeyedSubtree(
                    key: ValueKey('quotas-loading'),
                    child: QingyaQuotasSkeleton(),
                  ),
                ),
              )
            else if (mergedList.isEmpty)
              SliverPadding(
                padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 36),
                sliver: const SliverToBoxAdapter(
                  child: KeyedSubtree(
                    key: ValueKey('quotas-empty'),
                    child: DashboardCard(
                      child: EmptyState(
                        icon: Icons.donut_large_rounded,
                        title: '暂未检测到已登录的订阅代理',
                        subtitle: '在线设备登录受支持的代理后，会自动采集并显示 5 小时与周限额',
                      ),
                    ),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                  hPad,
                  0,
                  hPad,
                  diagGroups.isNotEmpty ? 0 : 36,
                ),
                sliver: SliverList.builder(
                  itemCount: rowCount,
                  itemBuilder: (context, r) {
                    if (cols == 1) {
                      final item = visibleList[r];
                      return Padding(
                        padding: EdgeInsets.only(top: r == 0 ? 0 : gap),
                        child: QingyaEntrance(
                          key: ValueKey(
                            'quota-$activeMachine-${item.primary.machineId}-${item.primary.agent}',
                          ),
                          index: r,
                          child: AgentQuotaTile(
                            merged: item,
                            now: _now,
                            elevated: true,
                            onTap: () => unawaited(
                              showQuotaDetailSheet(
                                context: context,
                                ref: ref,
                                merged: item,
                                now: _now,
                              ),
                            ),
                          ),
                        ),
                      );
                    }
                    return Padding(
                      padding: EdgeInsets.only(top: r == 0 ? 0 : gap),
                      child: IntrinsicHeight(
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (var col = 0; col < cols; col++) ...[
                              if (col > 0) const SizedBox(width: gap),
                              Expanded(
                                child: r * cols + col < visibleList.length
                                    ? () {
                                        final idx = r * cols + col;
                                        final item = visibleList[idx];
                                        return QingyaEntrance(
                                          key: ValueKey(
                                            'quota-$activeMachine-${item.primary.machineId}-${item.primary.agent}',
                                          ),
                                          index: idx,
                                          child: AgentQuotaTile(
                                            merged: item,
                                            now: _now,
                                            elevated: true,
                                            onTap: () => unawaited(
                                              showQuotaDetailSheet(
                                                context: context,
                                                ref: ref,
                                                merged: item,
                                                now: _now,
                                              ),
                                            ),
                                          ),
                                        );
                                      }()
                                    : const SizedBox.shrink(),
                              ),
                            ],
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            if (diagGroups.isNotEmpty)
              SliverPadding(
                padding: EdgeInsets.fromLTRB(hPad, 14, hPad, 36),
                sliver: SliverToBoxAdapter(
                  child: DashboardCard(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        InkWell(
                          borderRadius: BorderRadius.circular(QingyaRadius.xs),
                          onTap: () => setState(
                            () => _showDiagnostics = !_showDiagnostics,
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 2),
                            child: Row(
                              children: [
                                Icon(
                                  _showDiagnostics
                                      ? Icons.expand_less_rounded
                                      : Icons.expand_more_rounded,
                                  size: 18,
                                  color: c.textTertiary,
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    '已安装但未登录 / 未启用的代理（${diagGroups.fold<int>(0, (sum, g) => sum + g.items.length)} 项）',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w500,
                                      color: c.textSecondary,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        AnimatedSize(
                          duration:
                              QingyaMotion.duration(context, QingyaMotion.fast),
                          curve: QingyaMotion.enterCurve,
                          alignment: Alignment.topCenter,
                          child: _showDiagnostics
                              ? Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    const SizedBox(height: 10),
                                    const QingyaDashedDivider(),
                                    const SizedBox(height: 10),
                                    for (var gi = 0;
                                        gi < diagGroups.length;
                                        gi++) ...[
                                      if (gi > 0) ...[
                                        const SizedBox(height: 8),
                                        const QingyaDashedDivider(),
                                        const SizedBox(height: 8),
                                      ],
                                      if (diagGroups.length > 1) ...[
                                        Text(
                                          diagGroups[gi].machineName,
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            fontWeight: FontWeight.w600,
                                            color: c.textTertiary,
                                          ),
                                        ),
                                        const SizedBox(height: 6),
                                      ],
                                      for (final d in diagGroups[gi].items)
                                        Padding(
                                          padding:
                                              const EdgeInsets.only(bottom: 5),
                                          child: Row(
                                            children: [
                                              AgentIcon(
                                                agent: d.agent,
                                                size: 14,
                                              ),
                                              const SizedBox(width: 7),
                                              Text(
                                                agentDisplayName(d.agent),
                                                style: TextStyle(
                                                  fontSize: 12.5,
                                                  fontWeight: FontWeight.w500,
                                                  color: c.textPrimary,
                                                ),
                                              ),
                                              const SizedBox(width: 10),
                                              Expanded(
                                                child: Text(
                                                  d.message.isNotEmpty
                                                      ? d.message
                                                      : d.status,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  textAlign: TextAlign.end,
                                                  style: TextStyle(
                                                    fontSize: 12,
                                                    color: c.textTertiary,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                    ],
                                  ],
                                )
                              : const SizedBox.shrink(),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );

    final scrollBody = wide
        ? Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: kQingyaFluidMaxWidth),
              child: listContent,
            ),
          )
        : QingyaRefreshIndicator(
            onRefresh: _refresh,
            child: listContent,
          );

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: '订阅额度',
            leading: !wide
                ? QingyaHeaderIconButton(
                    icon: Icons.arrow_back_ios_new_rounded,
                    tooltip: '返回',
                    onTap: () {
                      if (context.canPop()) {
                        context.pop();
                      } else {
                        context.go('/home');
                      }
                    },
                  )
                : null,
            actions: [
              if (wide)
                QingyaHeaderIconButton(
                  icon: Icons.refresh_rounded,
                  tooltip: '刷新额度',
                  loading: quotaState.loading,
                  onTap: _refresh,
                ),
            ],
          ),
          Expanded(child: scrollBody),
        ],
      ),
    );
  }
}

class _QuotaPulseBar extends StatelessWidget {
  const _QuotaPulseBar({
    required this.totalCount,
    required this.healthyCount,
    required this.attentionCount,
    required this.criticalCount,
    required this.filter,
    required this.showFilter,
    required this.onFilterChanged,
  });

  final int totalCount;
  final int healthyCount;
  final int attentionCount;
  final int criticalCount;
  final _QuotaQuickFilter filter;
  final bool showFilter;
  final ValueChanged<_QuotaQuickFilter> onFilterChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final dotColor = criticalCount > 0
        ? c.confirm
        : (attentionCount > 0 ? c.working : c.done);

    Widget statSpan(String value, String label, {Color? valueColor}) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            value,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: valueColor ?? c.textPrimary,
              fontFeatures: kTabularFigures,
            ),
          ),
          if (label.isNotEmpty) ...[
            const SizedBox(width: 3),
            Text(
              label,
              style: TextStyle(fontSize: 12, color: c.textTertiary),
            ),
          ],
        ],
      );
    }

    Widget dotSep() => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Text('·', style: TextStyle(color: c.textTertiary)),
        );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              runSpacing: 6,
              children: [
                QingyaBreathingDot(
                  color: dotColor,
                  size: 7,
                  breathing: criticalCount > 0 || attentionCount > 0,
                ),
                const SizedBox(width: 8),
                statSpan('$totalCount', '个订阅账号'),
                if (attentionCount > 0) ...[
                  dotSep(),
                  statSpan(
                    '$attentionCount',
                    '需关注',
                    valueColor: criticalCount > 0 ? c.confirm : c.working,
                  ),
                ],
                if (healthyCount > 0 && attentionCount > 0) ...[
                  dotSep(),
                  statSpan('$healthyCount', '充裕', valueColor: c.done),
                ],
                dotSep(),
                Text(
                  '倒计时实时计算 · 点击卡片看明细',
                  style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                ),
              ],
            ),
          ),
          if (showFilter) ...[
            const SizedBox(width: 12),
            SegmentedToggle<_QuotaQuickFilter>(
              compact: true,
              value: filter,
              options: const [
                (_QuotaQuickFilter.all, '全部'),
                (_QuotaQuickFilter.attention, '需关注'),
              ],
              onChanged: onFilterChanged,
            ),
          ],
        ],
      ),
    );
  }
}

class _MachineFilterChip extends StatelessWidget {
  const _MachineFilterChip({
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
    void handleTap() {
      qingyaHapticSelection();
      onTap();
    }

    return QingyaTapScale(
      onTap: handleTap,
      pressedScale: 0.96,
      child: AnimatedContainer(
        duration: QingyaMotion.duration(context, QingyaMotion.fast),
        curve: QingyaMotion.enterCurve,
        decoration: BoxDecoration(
          color: selected ? c.textPrimary : c.surfaceSubtle,
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
        ),
        child: Material(
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
          child: InkWell(
            borderRadius: BorderRadius.circular(QingyaRadius.pill),
            onTap: handleTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: selected ? c.card : c.textSecondary,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
