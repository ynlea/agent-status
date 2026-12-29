import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/prefs/settings_store.dart';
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

/// 在弹窗/底部抽屉中呼出订阅额度面板（桌面端从用量页顶栏按钮触发）。
Future<void> showQuotasModal(BuildContext context) async {
  await showQingyaAdaptiveSheet<void>(
    context: context,
    desktopMaxWidth: 960,
    mobileHeightFactor: 0.9,
    expandMobileHeight: true,
    builder: (ctx) {
      final wide = isWideLayout(ctx);
      final h = (MediaQuery.sizeOf(ctx).height * 0.78).clamp(420.0, 760.0);
      const body = QuotasPage(embeddedInSheet: true);
      if (!wide) return body;
      return SizedBox(height: h, child: body);
    },
  );
}

/// 独立的订阅额度中心页：
/// - 桌面端由用量页顶栏「订阅额度」弹窗呼出；手机端从顶栏快捷按钮或预警条进入
/// - 去掉厚重外框套内框，以无框轻芽脉搏栏 + 独立悬浮卡片网格呈现，展示开关与未登录诊断收起至顶部配置弹窗
class QuotasPage extends ConsumerStatefulWidget {
  const QuotasPage({
    super.key,
    this.embeddedInSheet = false,
  });

  final bool embeddedInSheet;

  @override
  ConsumerState<QuotasPage> createState() => _QuotasPageState();
}

class _QuotasPageState extends ConsumerState<QuotasPage> {
  final _scrollCtrl = QingyaScrollController();
  Timer? _clockTimer;
  DateTime _now = DateTime.now();
  String _selectedMachineId = '';
  _QuotaQuickFilter _filter = _QuotaQuickFilter.all;

  @override
  void initState() {
    super.initState();
    _clockTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted &&
          (widget.embeddedInSheet || ShellBranchScope.isVisibleNow(context))) {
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

  Future<void> _openConfigSheet({
    required String activeMachine,
    required Map<String, String> machineNameMap,
    bool expandDiagnostics = false,
  }) async {
    await showQingyaAdaptiveSheet<void>(
      context: context,
      desktopMaxWidth: 500,
      builder: (_) => _QuotaConfigSheet(
        activeMachine: activeMachine,
        machineNameMap: machineNameMap,
        initialExpandDiagnostics: expandDiagnostics,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ShellFreezeConsumer(builder: _buildContent);
  }

  Widget _buildContent(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final wide = isWideLayout(context);
    final quotaState = ref.watch(quotaRepositoryProvider);
    final hiddenAgents = ref.watch(
      settingsProvider.select((s) => s.quotaHiddenAgents),
    );
    final hiddenSet = {
      for (final a in hiddenAgents)
        if (a.trim().isNotEmpty) a.trim().toLowerCase(),
    };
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

    final machineQuotas = activeMachine.isEmpty
        ? quotaState.quotas
        : quotaState.quotas
            .where((q) => q.machineId == activeMachine)
            .toList();
    final filteredQuotas = hiddenSet.isEmpty
        ? machineQuotas
        : machineQuotas
            .where((q) => !hiddenSet.contains(q.agent.trim().toLowerCase()))
            .toList();
    final allMachineMergedCount = mergeQuotasForDisplay(machineQuotas).length;
    final mergedList = mergeQuotasForDisplay(filteredQuotas);
    final hiddenAccountCount =
        (allMachineMergedCount - mergedList.length).clamp(0, allMachineMergedCount);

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

    // 统计未登录但已安装（或已禁用）的诊断条数，详情收起到配置弹窗中查看。
    var diagCount = 0;
    for (final mid in machineIds) {
      if (activeMachine.isNotEmpty && mid != activeMachine) continue;
      final raw = quotaState.diagnostics[mid] ?? const <QuotaDiagnostic>[];
      diagCount +=
          raw.where((d) => !d.loggedIn && (d.installed || d.disabled)).length;
    }

    final hPad = widget.embeddedInSheet ? 20.0 : qingyaHorizontalPadding(context);
    final listContent = LayoutBuilder(
      builder: (context, constraints) {
        final maxW = (constraints.maxWidth - hPad * 2)
            .clamp(0.0, kQingyaFluidMaxWidth);
        final rawCols = widget.embeddedInSheet
            ? (maxW >= 820 ? 3 : (maxW >= 540 ? 2 : 1))
            : (maxW >= 1840
                ? 5
                : (maxW >= 1340
                    ? 4
                    : (maxW >= 900 ? 3 : (maxW >= 560 ? 2 : 1))));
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
                        hiddenCount: hiddenAccountCount,
                        filter: effectiveFilter,
                        showFilter: attentionCount > 0 && mergedList.length >= 2,
                        onFilterChanged: (next) =>
                            setState(() => _filter = next),
                        onTapHidden: hiddenAccountCount > 0
                            ? () => unawaited(
                                  _openConfigSheet(
                                    activeMachine: activeMachine,
                                    machineNameMap: machineNameMap,
                                  ),
                                )
                            : null,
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
                sliver: SliverToBoxAdapter(
                  child: KeyedSubtree(
                    key: const ValueKey('quotas-empty'),
                    child: DashboardCard(
                      child: hiddenAccountCount > 0
                          ? EmptyState(
                              icon: Icons.visibility_off_outlined,
                              title: '当前展示的订阅代理已全部隐藏',
                              subtitle:
                                  '已隐藏 $hiddenAccountCount 个已登录订阅账号，可在显示配置中重新开启',
                              action: FilledButton.tonal(
                                onPressed: () => unawaited(
                                  _openConfigSheet(
                                    activeMachine: activeMachine,
                                    machineNameMap: machineNameMap,
                                  ),
                                ),
                                child: const Text('打开显示配置'),
                              ),
                            )
                          : EmptyState(
                              icon: Icons.donut_large_rounded,
                              title: '暂未检测到已登录的订阅代理',
                              subtitle:
                                  '在线设备登录受支持的代理后，会自动采集并显示 5 小时与周限额',
                              action: diagCount > 0
                                  ? OutlinedButton(
                                      onPressed: () => unawaited(
                                        _openConfigSheet(
                                          activeMachine: activeMachine,
                                          machineNameMap: machineNameMap,
                                          expandDiagnostics: true,
                                        ),
                                      ),
                                      child: Text('查看未登录代理（$diagCount 项）'),
                                    )
                                  : null,
                            ),
                    ),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 36),
                sliver: SliverList.builder(
                  itemCount: rowCount,
                  itemBuilder: (context, r) {
                    if (cols == 1) {
                      final item = visibleList[r];
                      return Padding(
                        padding: EdgeInsets.only(top: r == 0 ? 0 : gap),
                        child: QingyaEntrance(
                          key: ValueKey(
                            'quota-$activeMachine-${item.primary.machineId}-${item.primary.agent}-${item.primary.accountKey}',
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
                                            'quota-$activeMachine-${item.primary.machineId}-${item.primary.agent}-${item.primary.accountKey}',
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
          ],
        );
      },
    );

    final scrollBody = wide && !widget.embeddedInSheet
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

    if (widget.embeddedInSheet) {
      return Material(
        color: c.scaffold,
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.fromLTRB(20, 14, 12, 12),
              decoration: BoxDecoration(
                color: c.card,
                border: Border(bottom: BorderSide(color: c.hairline)),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.donut_large_rounded,
                    size: 18,
                    color: c.textPrimary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '订阅额度',
                      style: TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                  ),
                  QingyaHeaderIconButton(
                    icon: Icons.tune_rounded,
                    tooltip: '显示配置',
                    badgeDot: hiddenSet.isNotEmpty,
                    badgeColor: c.primary,
                    onTap: () => unawaited(
                      _openConfigSheet(
                        activeMachine: activeMachine,
                        machineNameMap: machineNameMap,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  QingyaHeaderIconButton(
                    icon: Icons.refresh_rounded,
                    tooltip: '刷新额度',
                    loading: quotaState.loading,
                    onTap: _refresh,
                  ),
                  const SizedBox(width: 4),
                  QingyaHeaderIconButton(
                    icon: Icons.close_rounded,
                    tooltip: '关闭',
                    onTap: () => Navigator.of(context).maybePop(),
                  ),
                ],
              ),
            ),
            Expanded(child: scrollBody),
          ],
        ),
      );
    }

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
              QingyaHeaderIconButton(
                icon: Icons.tune_rounded,
                tooltip: '显示配置',
                badgeDot: hiddenSet.isNotEmpty,
                badgeColor: c.primary,
                onTap: () => unawaited(
                  _openConfigSheet(
                    activeMachine: activeMachine,
                    machineNameMap: machineNameMap,
                  ),
                ),
              ),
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
    this.hiddenCount = 0,
    required this.filter,
    required this.showFilter,
    required this.onFilterChanged,
    this.onTapHidden,
  });

  final int totalCount;
  final int healthyCount;
  final int attentionCount;
  final int criticalCount;
  final int hiddenCount;
  final _QuotaQuickFilter filter;
  final bool showFilter;
  final ValueChanged<_QuotaQuickFilter> onFilterChanged;
  final VoidCallback? onTapHidden;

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
                if (hiddenCount > 0) ...[
                  dotSep(),
                  InkWell(
                    borderRadius: BorderRadius.circular(QingyaRadius.xs),
                    onTap: onTapHidden,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 3,
                        vertical: 1,
                      ),
                      child: Text(
                        '已隐藏 $hiddenCount 项',
                        style: TextStyle(
                          fontSize: 12,
                          color: c.textSecondary,
                          decoration: TextDecoration.underline,
                          decorationColor: c.border,
                        ),
                      ),
                    ),
                  ),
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

/// 订阅额度展示配置弹窗：
/// - 勾选/关闭需要展示与预警的代理（实时生效并本地持久化）
/// - 收纳「已安装但未登录 / 未启用的代理」诊断明细，保持主界面简洁
class _QuotaConfigSheet extends ConsumerStatefulWidget {
  const _QuotaConfigSheet({
    required this.activeMachine,
    required this.machineNameMap,
    this.initialExpandDiagnostics = false,
  });

  final String activeMachine;
  final Map<String, String> machineNameMap;
  final bool initialExpandDiagnostics;

  @override
  ConsumerState<_QuotaConfigSheet> createState() => _QuotaConfigSheetState();
}

class _QuotaConfigSheetState extends ConsumerState<_QuotaConfigSheet> {
  bool? _diagExpandedOverride;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final quotaState = ref.watch(quotaRepositoryProvider);
    final hiddenAgents = ref.watch(
      settingsProvider.select((s) => s.quotaHiddenAgents),
    );
    final hiddenSet = {
      for (final a in hiddenAgents)
        if (a.trim().isNotEmpty) a.trim().toLowerCase(),
    };

    // 按代理维度汇总当前已上报的账号数，并保留曾隐藏但当前暂未上报的代理以便恢复。
    final quotasByAgent = <String, List<AgentQuotaSnapshot>>{};
    for (final q in quotaState.quotas) {
      final ag = q.agent.trim().toLowerCase();
      if (ag.isEmpty) continue;
      quotasByAgent.putIfAbsent(ag, () => <AgentQuotaSnapshot>[]).add(q);
    }
    final allAgents = <String>{
      ...quotasByAgent.keys,
      ...hiddenSet,
    }.toList()
      ..sort((a, b) {
        final aHas = quotasByAgent.containsKey(a);
        final bHas = quotasByAgent.containsKey(b);
        if (aHas != bHas) return aHas ? -1 : 1;
        return agentDisplayName(a).compareTo(agentDisplayName(b));
      });

    final diagMachineIds = <String>{
      for (final q in quotaState.quotas) q.machineId,
      ...quotaState.diagnostics.keys,
    }.toList()
      ..sort(
        (a, b) => (widget.machineNameMap[a] ?? a)
            .compareTo(widget.machineNameMap[b] ?? b),
      );

    final diagGroups =
        <({String machineId, String machineName, List<QuotaDiagnostic> items})>[];
    for (final mid in diagMachineIds) {
      if (widget.activeMachine.isNotEmpty && mid != widget.activeMachine) {
        continue;
      }
      final raw = quotaState.diagnostics[mid] ?? const <QuotaDiagnostic>[];
      final interesting =
          raw.where((d) => !d.loggedIn && (d.installed || d.disabled)).toList();
      if (interesting.isNotEmpty) {
        diagGroups.add((
          machineId: mid,
          machineName: widget.machineNameMap[mid] ?? mid,
          items: interesting,
        ));
      }
    }
    final diagTotal =
        diagGroups.fold<int>(0, (sum, g) => sum + g.items.length);
    final showDiagBody = _diagExpandedOverride ??
        (widget.initialExpandDiagnostics || allAgents.isEmpty);

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 22),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '订阅额度显示配置',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
              ),
              IconButton(
                tooltip: '关闭',
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  Icons.close_rounded,
                  size: 18,
                  color: c.textTertiary,
                ),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            '关闭不关注的代理后，订阅额度页与低额度角标提醒均会同步隐藏',
            style: TextStyle(
              fontSize: 12,
              color: c.textTertiary,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Text(
                '展示的代理',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: c.textSecondary,
                ),
              ),
              const Spacer(),
              if (hiddenSet.isNotEmpty)
                TextButton(
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () => unawaited(
                    ref
                        .read(settingsProvider.notifier)
                        .clearQuotaHiddenAgents(),
                  ),
                  child: const Text(
                    '全部显示',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          if (allAgents.isEmpty)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(QingyaRadius.md),
                border: Border.all(color: c.hairline),
              ),
              child: Text(
                '暂未检测到已登录的订阅代理',
                style: TextStyle(fontSize: 12.5, color: c.textTertiary),
              ),
            )
          else
            Container(
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(QingyaRadius.md),
                border: Border.all(color: c.hairline),
              ),
              clipBehavior: Clip.antiAlias,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < allAgents.length; i++) ...[
                    if (i > 0)
                      Divider(height: 1, thickness: 1, color: c.hairline),
                    () {
                      final ag = allAgents[i];
                      final snaps = quotasByAgent[ag] ?? const [];
                      final accountCount = mergeQuotasForDisplay(snaps).length;
                      final shown = !hiddenSet.contains(ag);
                      final subtitle = accountCount > 0
                          ? (shown
                              ? '$accountCount 个账号 · 展示中'
                              : '$accountCount 个账号 · 已隐藏')
                          : '当前未上报 · 已隐藏';

                      void toggle(bool nextShown) {
                        qingyaHapticSelection();
                        unawaited(
                          ref
                              .read(settingsProvider.notifier)
                              .setQuotaAgentHidden(ag, !nextShown),
                        );
                      }

                      return Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTap: () => toggle(!shown),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                            child: Row(
                              children: [
                                Opacity(
                                  opacity: shown ? 1.0 : 0.45,
                                  child: AgentIcon(agent: ag, size: 22),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        agentDisplayName(ag),
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w600,
                                          color: shown
                                              ? c.textPrimary
                                              : c.textSecondary,
                                        ),
                                      ),
                                      const SizedBox(height: 1),
                                      Text(
                                        subtitle,
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: c.textTertiary,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                Switch(
                                  value: shown,
                                  onChanged: toggle,
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    }(),
                  ],
                ],
              ),
            ),
          if (diagGroups.isNotEmpty) ...[
            const SizedBox(height: 14),
            Container(
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(QingyaRadius.md),
                border: Border.all(color: c.hairline),
              ),
              clipBehavior: Clip.antiAlias,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Material(
                    color: Colors.transparent,
                    child: InkWell(
                      onTap: () =>
                          setState(() => _diagExpandedOverride = !showDiagBody),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 11,
                        ),
                        child: Row(
                          children: [
                            Icon(
                              showDiagBody
                                  ? Icons.expand_less_rounded
                                  : Icons.expand_more_rounded,
                              size: 18,
                              color: c.textTertiary,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                '已安装但未登录 / 未启用的代理（$diagTotal 项）',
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
                  ),
                  AnimatedSize(
                    duration: QingyaMotion.duration(context, QingyaMotion.fast),
                    curve: QingyaMotion.enterCurve,
                    alignment: Alignment.topCenter,
                    child: showDiagBody
                        ? Padding(
                            padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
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
                                      padding: const EdgeInsets.only(bottom: 5),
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
                                              overflow: TextOverflow.ellipsis,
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
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}
