import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../data/repo/session_history_repository.dart';
import '../../../data/repo/usage_events_repository.dart';
import '../../../data/repo/usage_insight_repository.dart';
import '../../../data/repo/usage_repository.dart';
import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../../pages/session_detail_page.dart';
import '../../shell/responsive_layout.dart';
import '../charts/token_composition_bar.dart';
import '../common/glass_surface.dart';
import '../common/skeleton.dart';
import '../common/smooth_scroll.dart';
import 'usage_insight_charts.dart';
import 'usage_insight_sections.dart';

/// 抽屉底部操作回调（将筛选回写到用量页或按需跳转到关联会话/调用明细）。
class UsageInsightActions {
  const UsageInsightActions({
    this.filterActive = false,
    this.onTogglePageFilter,
    this.onOpenSessions,
    this.onOpenRecords,
  });

  final bool filterActive;
  final void Function(UsageInsightRequest req, UsageInsightData? data)?
      onTogglePageFilter;
  final void Function(UsageInsightRequest req, UsageInsightData? data)?
      onOpenSessions;
  final void Function(UsageInsightRequest req, UsageInsightData? data)?
      onOpenRecords;
}

/// 统一弹出用量洞察详情：
/// - 宽屏桌面端：从右侧滑出毛玻璃详情抽屉（支持点击关联会话在同抽屉内继续下钻）
/// - 手机紧凑屏：可下拉关闭的大高底部抽屉
Future<void> showUsageInsightDrawer(
  BuildContext context, {
  required UsageInsightRequest request,
  required String initialTitle,
  UsageInsightActions actions = const UsageInsightActions(),
}) {
  if (isWideLayout(context)) {
    return showQingyaDetailDrawer<void>(
      context,
      title: initialTitle,
      width: 720,
      child: UsageInsightDrawerContent(
        initialRequest: request,
        initialTitle: initialTitle,
        actions: actions,
        inDesktopDrawer: true,
      ),
    );
  }
  return showQingyaAdaptiveSheet<void>(
    context: context,
    expandMobileHeight: true,
    mobileHeightFactor: 0.92,
    builder: (_) => UsageInsightDrawerContent(
      initialRequest: request,
      initialTitle: initialTitle,
      actions: actions,
      inDesktopDrawer: false,
    ),
  );
}

class UsageInsightDrawerContent extends ConsumerStatefulWidget {
  const UsageInsightDrawerContent({
    super.key,
    required this.initialRequest,
    required this.initialTitle,
    this.actions = const UsageInsightActions(),
    this.inDesktopDrawer = false,
  });

  final UsageInsightRequest initialRequest;
  final String initialTitle;
  final UsageInsightActions actions;
  final bool inDesktopDrawer;

  @override
  ConsumerState<UsageInsightDrawerContent> createState() =>
      _UsageInsightDrawerContentState();
}

class _UsageInsightDrawerContentState
    extends ConsumerState<UsageInsightDrawerContent> {
  late UsageInsightRequest _req = widget.initialRequest;
  bool _reverseDay = false;

  @override
  void didUpdateWidget(covariant UsageInsightDrawerContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialRequest != widget.initialRequest) {
      _req = widget.initialRequest;
    }
  }

  String _kindBadge(String kind, String? moverDim) => switch (kind) {
        'model' => '模型档案',
        'agent' => '渠道体检',
        'project' => '项目账单',
        'machine' => '设备画像',
        'day' => '单日日报',
        'rhythm' => '工作节律',
        'mover' => switch (moverDim) {
            'agent' => '渠道异动',
            'project' => '项目异动',
            'machine' => '设备异动',
            _ => '模型异动',
          },
        _ => '用量详情',
      };

  DateTime? _parseLocalDay(String key) {
    if (key.length != 10) return null;
    final y = int.tryParse(key.substring(0, 4));
    final m = int.tryParse(key.substring(5, 7));
    final d = int.tryParse(key.substring(8, 10));
    if (y == null || m == null || d == null) return null;
    return DateTime(y, m, d);
  }

  String _fmtLocalDay(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  bool _canStepNextDay() {
    if (_req.kind != 'day') return false;
    final cur = _parseLocalDay(_req.key);
    if (cur == null) return false;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    return cur.isBefore(today);
  }

  void _stepDay(int deltaDays) {
    final cur = _parseLocalDay(_req.key);
    if (cur == null) return;
    final next = cur.add(Duration(days: deltaDays));
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    if (next.isAfter(today)) return;
    setState(() {
      _reverseDay = deltaDays < 0;
      _req = _req.copyWith(key: _fmtLocalDay(next));
    });
  }

  void _closeDrawer() {
    final stack = QingyaDrawerStack.maybeOf(context);
    if (stack != null) {
      stack.closeAll();
      return;
    }
    // 移动端底部抽屉须同步弹出，避免 maybePop 异步微任务在目标页 push 后误关新页。
    final nav = Navigator.of(context);
    if (nav.canPop()) {
      nav.pop();
    }
  }

  void _openSessionDetail(SessionHistoryItem item) {
    if (isWideLayout(context)) {
      unawaited(
        showQingyaDetailDrawer(
          context,
          title: item.title,
          child: SessionDetailPage(
            machineId: item.machineId,
            agent: item.agent,
            sessionId: item.sessionId,
            embedded: true,
          ),
        ),
      );
      return;
    }
    final router = GoRouter.of(context);
    final nav = Navigator.of(context);
    if (nav.canPop()) {
      nav.pop();
    }
    unawaited(
      router.push(
        '/sessions/${Uri.encodeComponent(item.machineId)}/${Uri.encodeComponent(item.agent)}/${Uri.encodeComponent(item.sessionId)}',
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final asyncData = ref.watch(usageInsightProvider(_req));
    final data = asyncData.valueOrNull;

    final headerTitle = (data != null && data.title.isNotEmpty)
        ? (_req.kind == 'agent' ? agentDisplayName(data.title) : data.title)
        : (_req.kind == 'day' ? _req.key : widget.initialTitle);
    final headerSub = data?.subtitle ?? '';

    final canToggleFilter = widget.actions.onTogglePageFilter != null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 顶部吸顶标题栏
        Container(
          padding: EdgeInsets.fromLTRB(
            20,
            widget.inDesktopDrawer ? 16 : 6,
            12,
            12,
          ),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: c.hairline)),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: c.primarySoft,
                            borderRadius:
                                BorderRadius.circular(QingyaRadius.pill),
                          ),
                          child: Text(
                            _kindBadge(_req.kind, _req.moverDim),
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              color: c.primary,
                            ),
                          ),
                        ),
                        if (headerSub.isNotEmpty) ...[
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              headerSub,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: c.textTertiary,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 5),
                    Text(
                      headerTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        color: c.textPrimary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ],
                ),
              ),
              if (_req.kind == 'day') ...[
                IconButton(
                  tooltip: '前一天',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _stepDay(-1),
                  icon: Icon(
                    Icons.chevron_left_rounded,
                    size: 20,
                    color: c.textSecondary,
                  ),
                ),
                IconButton(
                  tooltip: '后一天',
                  visualDensity: VisualDensity.compact,
                  onPressed: _canStepNextDay() ? () => _stepDay(1) : null,
                  icon: Icon(
                    Icons.chevron_right_rounded,
                    size: 20,
                    color: _canStepNextDay()
                        ? c.textSecondary
                        : c.textTertiary.withValues(alpha: 0.35),
                  ),
                ),
              ],
              IconButton(
                tooltip: '刷新',
                visualDensity: VisualDensity.compact,
                onPressed: () => ref.invalidate(usageInsightProvider(_req)),
                icon: Icon(
                  Icons.refresh_rounded,
                  size: 18,
                  color: c.textSecondary,
                ),
              ),
              IconButton(
                tooltip: '关闭',
                visualDensity: VisualDensity.compact,
                onPressed: _closeDrawer,
                icon: Icon(
                  Icons.close_rounded,
                  size: 19,
                  color: c.textSecondary,
                ),
              ),
            ],
          ),
        ),

        // 主内容区
        Expanded(
          child: QingyaSharedAxisSwitcher(
            reverse: _reverseDay,
            fillAvailableSpace: true,
            child: KeyedSubtree(
              key: ValueKey(
                'insight-${_req.kind}-${_req.key}-${asyncData.isLoading ? 'loading' : (asyncData.hasError ? 'error' : 'data')}',
              ),
              child: asyncData.when(
                loading: () => const _InsightLoadingBody(),
                error: (err, _) => Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.cloud_off_rounded,
                          size: 32,
                          color: c.textTertiary,
                        ),
                        const SizedBox(height: 10),
                        Text(
                          '加载详情失败',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '$err',
                          textAlign: TextAlign.center,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: c.textTertiary),
                        ),
                        const SizedBox(height: 14),
                        OutlinedButton.icon(
                          onPressed: () =>
                              ref.invalidate(usageInsightProvider(_req)),
                          icon: const Icon(Icons.refresh_rounded, size: 16),
                          label: const Text('重试'),
                        ),
                      ],
                    ),
                  ),
                ),
                data: (d) => _buildBody(context, d),
              ),
            ),
          ),
        ),

        // 底部操作栏：统一按钮高度与主次层级，宽屏左右分区、窄屏规整排布并避让系统安全区
        if (canToggleFilter ||
            widget.actions.onOpenRecords != null ||
            widget.actions.onOpenSessions != null)
          _InsightActionFooter(
            inDesktopDrawer: widget.inDesktopDrawer,
            filterActive: widget.actions.filterActive,
            onToggleFilter: canToggleFilter
                ? () {
                    _closeDrawer();
                    widget.actions.onTogglePageFilter?.call(_req, data);
                  }
                : null,
            onOpenRecords: widget.actions.onOpenRecords != null
                ? () {
                    _closeDrawer();
                    widget.actions.onOpenRecords?.call(_req, data);
                  }
                : null,
            onOpenSessions: widget.actions.onOpenSessions != null
                ? () {
                    _closeDrawer();
                    widget.actions.onOpenSessions?.call(_req, data);
                  }
                : null,
          ),
      ],
    );
  }

  Widget _buildBody(BuildContext context, UsageInsightData d) {
    final c = context.qingya;
    final byHour = d.trendGroupBy == 'hour';
    final extra = d.extra;
    final sections = <Widget>[];

    void addSection(Widget w) {
      if (sections.isNotEmpty) {
        sections.add(const SizedBox(height: 12));
      }
      sections.add(w);
    }

    switch (d.kind) {
      case 'model':
        addSection(
          InsightKpiStrip(
            metrics: d.summary,
          ),
        );
        if (d.modelInfo != null) {
          addSection(ModelProfileCard(info: d.modelInfo!));
        }
        addSection(
          InsightSpeedCompareStrip(
            metrics: d.summary,
            baseline: d.baselineSummary,
            baselineLabel: '全站均值',
          ),
        );
        addSection(TokenAnatomyStripCard(metrics: d.summary));
        addSection(
          InsightMiniTrendChart(
            title: byHour ? '按小时趋势' : '按日消耗趋势',
            groups: d.trend,
            byHour: byHour,
          ),
        );
        if (d.promptTiers.isNotEmpty) {
          addSection(InsightPromptTiersCard(tiers: d.promptTiers));
        }
        if (d.compareModels.isNotEmpty) {
          addSection(
            ModelWhatIfCalculatorCard(
              currentMetrics: d.summary,
              candidates: d.compareModels,
              tiers: d.promptTiers,
              cacheWrite1hTokens: extra?.cacheWrite1hTokens ?? 0,
            ),
          );
        }
        if (d.byAgent.isNotEmpty) {
          addSection(
            InsightShareListCard(
              title: '调用渠道分布',
              dimension: 'agent',
              groups: d.byAgent,
            ),
          );
        }
        if (d.byProject.isNotEmpty) {
          addSection(
            InsightShareListCard(
              title: '关联项目分布',
              dimension: 'project',
              groups: d.byProject,
            ),
          );
        }
        if (d.topSessions.isNotEmpty) {
          addSection(
            InsightTopSessionsCard(
              title: '关联重度会话',
              sessions: d.topSessions,
              onTapSession: _openSessionDetail,
            ),
          );
        }

      case 'agent':
        addSection(InsightKpiStrip(metrics: d.summary));
        if (extra != null) {
          addSection(AgentHealthCard(extra: extra));
        }
        addSection(
          InsightSpeedCompareStrip(
            metrics: d.summary,
            baseline: d.baselineSummary,
            baselineLabel: '全站均值',
          ),
        );
        addSection(TokenAnatomyStripCard(metrics: d.summary));
        addSection(
          InsightMiniTrendChart(
            title: byHour ? '按小时趋势' : '按日趋势',
            groups: d.trend,
            byHour: byHour,
          ),
        );
        if (d.byModel.isNotEmpty) {
          addSection(
            InsightShareListCard(
              title: '常用模型偏好',
              dimension: 'model',
              groups: d.byModel,
            ),
          );
        }
        if (d.byProject.isNotEmpty) {
          addSection(
            InsightShareListCard(
              title: '关联项目分布',
              dimension: 'project',
              groups: d.byProject,
            ),
          );
        }
        if (d.topSessions.isNotEmpty) {
          addSection(
            InsightTopSessionsCard(
              title: '高耗会话',
              sessions: d.topSessions,
              onTapSession: _openSessionDetail,
            ),
          );
        }

      case 'project':
        addSection(InsightKpiStrip(metrics: d.summary));
        if (extra != null) {
          addSection(ProjectBillMetaCard(extra: extra));
        }
        addSection(TokenAnatomyStripCard(metrics: d.summary));
        addSection(
          InsightMiniTrendChart(
            title: byHour ? '项目按小时消耗' : '项目研发成本曲线',
            groups: d.trend,
            byHour: byHour,
          ),
        );
        if (d.promptTiers.isNotEmpty) {
          addSection(InsightPromptTiersCard(tiers: d.promptTiers));
        }
        if (d.byModel.isNotEmpty) {
          addSection(
            InsightShareListCard(
              title: '模型分工',
              dimension: 'model',
              groups: d.byModel,
            ),
          );
        }
        if (d.byAgent.isNotEmpty) {
          addSection(
            InsightShareListCard(
              title: '渠道分工',
              dimension: 'agent',
              groups: d.byAgent,
            ),
          );
        }
        if (d.topSessions.isNotEmpty) {
          addSection(
            InsightTopSessionsCard(
              title: '最贵会话复盘',
              sessions: d.topSessions,
              onTapSession: _openSessionDetail,
            ),
          );
        }

      case 'machine':
        addSection(InsightKpiStrip(metrics: d.summary));
        if (extra != null) {
          addSection(MachineProfileCard(extra: extra));
        }
        if (d.hourProfile.isNotEmpty) {
          addSection(
            InsightHourProfileChart(
              title: '24 小时活跃分布',
              subtitle: '看清这台设备的日常协作时段',
              hours: d.hourProfile,
            ),
          );
        }
        addSection(
          InsightMiniTrendChart(
            title: byHour ? '按小时趋势' : '按日消耗趋势',
            groups: d.trend,
            byHour: byHour,
          ),
        );
        if (d.byProject.isNotEmpty) {
          addSection(
            InsightShareListCard(
              title: '主力项目',
              dimension: 'project',
              groups: d.byProject,
            ),
          );
        }
        if (d.byAgent.isNotEmpty) {
          addSection(
            InsightShareListCard(
              title: '使用渠道',
              dimension: 'agent',
              groups: d.byAgent,
            ),
          );
        }
        if (d.byModel.isNotEmpty) {
          addSection(
            InsightShareListCard(
              title: '使用模型',
              dimension: 'model',
              groups: d.byModel,
            ),
          );
        }
        if (d.topSessions.isNotEmpty) {
          addSection(
            InsightTopSessionsCard(
              title: '重度会话',
              sessions: d.topSessions,
              onTapSession: _openSessionDetail,
            ),
          );
        }

      case 'day':
        addSection(
          InsightKpiStrip(
            metrics: d.summary,
            compareMetrics: d.baselineSummary,
            compareLabel: '较前一日',
          ),
        );
        if (d.hourProfile.isNotEmpty) {
          addSection(
            InsightHourProfileChart(
              title: '当日 24 小时消耗时间轴',
              hours: d.hourProfile,
            ),
          );
        }
        addSection(TokenAnatomyStripCard(metrics: d.summary));
        if (d.byProject.isNotEmpty) {
          addSection(
            InsightShareListCard(
              title: '当日主力项目',
              dimension: 'project',
              groups: d.byProject,
            ),
          );
        }
        if (d.byModel.isNotEmpty) {
          addSection(
            InsightShareListCard(
              title: '当日模型分布',
              dimension: 'model',
              groups: d.byModel,
            ),
          );
        }
        if (d.byAgent.isNotEmpty) {
          addSection(
            InsightShareListCard(
              title: '当日渠道分布',
              dimension: 'agent',
              groups: d.byAgent,
            ),
          );
        }
        if (d.topSessions.isNotEmpty) {
          addSection(
            InsightTopSessionsCard(
              title: '当日重度会话',
              sessions: d.topSessions,
              onTapSession: _openSessionDetail,
            ),
          );
        }

      case 'rhythm':
        addSection(InsightKpiStrip(metrics: d.summary));
        addSection(
          InsightSpeedCompareStrip(
            metrics: d.summary,
            baseline: d.baselineSummary,
            baselineLabel: '近14天均值',
          ),
        );
        if (d.hourProfile.isNotEmpty) {
          addSection(
            InsightHourProfileChart(
              title: '该星期 24 小时分布',
              hours: d.hourProfile,
            ),
          );
        }
        if (d.weekdayProfile.isNotEmpty) {
          addSection(
            InsightWeekdayProfileChart(
              title: '该时刻周一至周日分布',
              weekdays: d.weekdayProfile,
            ),
          );
        }
        addSection(TokenAnatomyStripCard(metrics: d.summary));
        if (d.byProject.isNotEmpty) {
          addSection(
            InsightShareListCard(
              title: '该时段常做项目',
              dimension: 'project',
              groups: d.byProject,
            ),
          );
        }
        if (d.byModel.isNotEmpty) {
          addSection(
            InsightShareListCard(
              title: '该时段常用模型',
              dimension: 'model',
              groups: d.byModel,
            ),
          );
        }
        if (d.byAgent.isNotEmpty) {
          addSection(
            InsightShareListCard(
              title: '该时段常用渠道',
              dimension: 'agent',
              groups: d.byAgent,
            ),
          );
        }
        if (d.topSessions.isNotEmpty) {
          addSection(
            InsightTopSessionsCard(
              title: '代表性会话',
              sessions: d.topSessions,
              onTapSession: _openSessionDetail,
            ),
          );
        }

      case 'mover':
        addSection(
          InsightKpiStrip(
            metrics: d.summary,
            compareMetrics: d.baselineSummary,
            compareLabel: '较上期',
          ),
        );
        if (extra?.moverFactors != null) {
          addSection(MoverAttributionCard(factors: extra!.moverFactors!));
        }
        addSection(
          InsightDualCompareChart(
            current: d.trend,
            previous: d.previousTrend,
            byHour: byHour,
            currentFrom: d.from ?? _req.from,
            currentTo: d.to ?? _req.to,
            previousFrom: _req.prevFrom,
            previousTo: _req.prevTo,
          ),
        );
        if (d.modelInfo != null) {
          addSection(ModelProfileCard(info: d.modelInfo!));
        }
        if (d.byProject.isNotEmpty) {
          addSection(
            InsightShareListCard(
              title: '拉动关联项目',
              dimension: 'project',
              groups: d.byProject,
            ),
          );
        }
        if (d.byModel.isNotEmpty) {
          addSection(
            InsightShareListCard(
              title: '拉动关联模型',
              dimension: 'model',
              groups: d.byModel,
            ),
          );
        }
        if (d.byAgent.isNotEmpty) {
          addSection(
            InsightShareListCard(
              title: '拉动关联渠道',
              dimension: 'agent',
              groups: d.byAgent,
            ),
          );
        }
        if (d.topSessions.isNotEmpty) {
          addSection(
            InsightTopSessionsCard(
              title: '本期关联会话',
              sessions: d.topSessions,
              onTapSession: _openSessionDetail,
            ),
          );
        }
    }

    if (d.summary.eventCount == 0 && d.kind != 'mover') {
      sections.insert(
        0,
        Container(
          margin: const EdgeInsets.only(bottom: 12),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: c.surfaceSubtle,
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
          ),
          child: Text(
            '当前时间范围内暂无该维度的调用记录',
            style: TextStyle(fontSize: 12.5, color: c.textSecondary),
          ),
        ),
      );
    }

    return QingyaScrollHost(
      builder: (context, scrollCtrl) => ListView(
        controller: scrollCtrl,
        physics: qingyaScrollPhysics(),
        cacheExtent: kQingyaScrollCacheExtent,
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
        children: sections,
      ),
    );
  }
}

class _InsightLoadingBody extends StatelessWidget {
  const _InsightLoadingBody();

  @override
  Widget build(BuildContext context) {
    return QingyaShimmer(
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
        children: const [
          Row(
            children: [
              Expanded(child: QingyaSkeletonBox(height: 78)),
              SizedBox(width: 10),
              Expanded(child: QingyaSkeletonBox(height: 78)),
            ],
          ),
          SizedBox(height: 12),
          QingyaSkeletonBox(height: 168),
          SizedBox(height: 12),
          QingyaSkeletonBox(height: 184),
          SizedBox(height: 12),
          QingyaSkeletonBox(height: 140),
        ],
      ),
    );
  }
}

/// 便捷工具：将 UsageRangePreset 映射为调用明细页的时间范围。
UsageEventsRange mapUsagePresetToEventsRange(UsageRangePreset preset) {
  return switch (preset) {
    UsageRangePreset.today => UsageEventsRange.today,
    UsageRangePreset.day1 => UsageEventsRange.day1,
    UsageRangePreset.day7 => UsageEventsRange.day7,
    UsageRangePreset.day30 => UsageEventsRange.day30,
    UsageRangePreset.all => UsageEventsRange.all,
    UsageRangePreset.custom => UsageEventsRange.custom,
  };
}

/// 便捷工具：按点击的洞察维度跳转到已筛选的历史会话页。
void openSessionsForInsight(
  BuildContext context,
  WidgetRef ref, {
  required UsageInsightRequest req,
  required UsageQueryState pageQuery,
  required List<Machine> machines,
  UsageInsightData? data,
}) {
  final baseMachine = pageQuery.machineId ?? '';
  final baseAgent = pageQuery.agent ?? '';
  final dim = req.kind == 'mover' ? (req.moverDim ?? 'model') : req.kind;

  switch (dim) {
    case 'agent':
      navigateToFilteredHistory(
        context,
        ref,
        agent: req.key,
        machineId: baseMachine,
        sort: 'real_usage',
      );
    case 'machine':
      var targetId = data?.extra?.machineId ?? '';
      if (targetId.isEmpty) {
        targetId = req.key;
        for (final m in machines) {
          if (m.machineId == req.key || m.machineName == req.key) {
            targetId = m.machineId;
            break;
          }
        }
      }
      navigateToFilteredHistory(
        context,
        ref,
        machineId: targetId,
        agent: baseAgent,
        sort: 'real_usage',
      );
    case 'model':
      navigateToFilteredHistory(
        context,
        ref,
        query: req.key,
        machineId: baseMachine,
        agent: baseAgent,
        sort: 'real_usage',
      );
    case 'project':
      var projTerm = req.key;
      if (projTerm.contains('\x1f')) {
        final parts = projTerm.split('\x1f');
        projTerm = parts.length > 1 ? parts[1] : parts.first;
      }
      final segs = projTerm
          .replaceAll('\\', '/')
          .split('/')
          .where((e) => e.isNotEmpty)
          .toList();
      navigateToFilteredHistory(
        context,
        ref,
        query: segs.isEmpty ? projTerm : segs.last,
        machineId: data?.extra?.machineId.isNotEmpty == true
            ? data!.extra!.machineId
            : baseMachine,
        agent: baseAgent,
        sort: 'real_usage',
      );
    case 'day':
      final parts = req.key.split('-');
      DateTime? day;
      if (parts.length == 3) {
        final y = int.tryParse(parts[0]);
        final m = int.tryParse(parts[1]);
        final d = int.tryParse(parts[2]);
        if (y != null && m != null && d != null) day = DateTime(y, m, d);
      }
      if (day != null) {
        navigateToFilteredHistory(
          context,
          ref,
          machineId: baseMachine,
          agent: baseAgent,
          customFrom: DateTime(day.year, day.month, day.day),
          customTo: DateTime(day.year, day.month, day.day, 23, 59, 59),
          customDateLabel: req.key,
          sort: 'real_usage',
        );
      } else {
        navigateToFilteredHistory(
          context,
          ref,
          machineId: baseMachine,
          agent: baseAgent,
          sort: 'real_usage',
        );
      }
    default:
      navigateToFilteredHistory(
        context,
        ref,
        machineId: baseMachine,
        agent: baseAgent,
        sort: 'real_usage',
      );
  }
}

/// 便捷工具：按点击的洞察维度跳转到调用记录明细页。
void openRecordsForInsight(
  BuildContext context,
  WidgetRef ref, {
  required UsageInsightRequest req,
  required UsageQueryState pageQuery,
  required List<Machine> machines,
  UsageInsightData? data,
}) {
  final baseMachine = pageQuery.machineId ?? '';
  final baseAgent = pageQuery.agent ?? '';
  final dim = req.kind == 'mover' ? (req.moverDim ?? 'model') : req.kind;
  var range = mapUsagePresetToEventsRange(pageQuery.preset);
  var customFrom = pageQuery.customFrom;
  var customTo = pageQuery.customTo;
  String? customLabel;
  var machineId = baseMachine;
  var agent = baseAgent;
  var model = '';
  var query = '';

  switch (dim) {
    case 'model':
      model = req.key;
    case 'agent':
      agent = req.key;
    case 'machine':
      machineId = data?.extra?.machineId ?? '';
      if (machineId.isEmpty) {
        machineId = req.key;
        for (final m in machines) {
          if (m.machineId == req.key || m.machineName == req.key) {
            machineId = m.machineId;
            break;
          }
        }
      }
    case 'project':
      if (data?.extra?.machineId.isNotEmpty == true) {
        machineId = data!.extra!.machineId;
      }
      var projTerm = req.key;
      if (projTerm.contains('\x1f')) {
        final parts = projTerm.split('\x1f');
        projTerm = parts.length > 1 ? parts[1] : parts.first;
      }
      final segs = projTerm
          .replaceAll('\\', '/')
          .split('/')
          .where((e) => e.isNotEmpty)
          .toList();
      query = segs.isEmpty ? projTerm : segs.last;
    case 'day':
      final parts = req.key.split('-');
      if (parts.length == 3) {
        final y = int.tryParse(parts[0]);
        final m = int.tryParse(parts[1]);
        final d = int.tryParse(parts[2]);
        if (y != null && m != null && d != null) {
          range = UsageEventsRange.custom;
          customFrom = DateTime(y, m, d);
          customTo = DateTime(y, m, d, 23, 59, 59);
          customLabel = req.key;
        }
      }
    case 'rhythm':
      range = UsageEventsRange.day30;
  }

  navigateToRequestRecords(
    context,
    ref,
    range: range,
    customFrom: customFrom,
    customTo: customTo,
    customDateLabel: customLabel,
    machineId: machineId,
    agent: agent,
    model: model,
    query: query,
  );
}

enum _FooterButtonStyle { filter, secondary, primary }

/// 洞察抽屉底部操作栏：
/// - 全部按钮统一 38px 高度与字号，明确单一主按钮视觉层级（避免主题导致双主色打架）
/// - 宽屏：筛选操作居左、跳转操作居右单行齐平；窄屏：筛选独立占行 + 底部双按钮等宽并排
class _InsightActionFooter extends StatelessWidget {
  const _InsightActionFooter({
    required this.inDesktopDrawer,
    required this.filterActive,
    this.onToggleFilter,
    this.onOpenRecords,
    this.onOpenSessions,
  });

  final bool inDesktopDrawer;
  final bool filterActive;
  final VoidCallback? onToggleFilter;
  final VoidCallback? onOpenRecords;
  final VoidCallback? onOpenSessions;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;

    Widget buildFilterButton({required bool expand}) => _FooterActionButton(
          icon: filterActive
              ? Icons.filter_alt_off_rounded
              : Icons.filter_alt_rounded,
          label: filterActive ? '取消本页筛选' : '套用到用量筛选',
          style: _FooterButtonStyle.filter,
          active: filterActive,
          expand: expand,
          onTap: onToggleFilter!,
        );

    Widget buildRecordsButton({required bool expand}) => _FooterActionButton(
          icon: Icons.receipt_long_rounded,
          label: '调用明细',
          style: _FooterButtonStyle.secondary,
          expand: expand,
          onTap: onOpenRecords!,
        );

    Widget buildSessionsButton({required bool expand}) => _FooterActionButton(
          icon: Icons.forum_outlined,
          label: '查看关联会话',
          style: _FooterButtonStyle.primary,
          expand: expand,
          onTap: onOpenSessions!,
        );

    return Container(
      decoration: BoxDecoration(
        color: c.cardElevated,
        border: Border(top: BorderSide(color: c.hairline)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            inDesktopDrawer ? 20 : 16,
            10,
            inDesktopDrawer ? 20 : 16,
            inDesktopDrawer ? 12 : 10,
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final hasFilter = onToggleFilter != null;
              final hasRecords = onOpenRecords != null;
              final hasSessions = onOpenSessions != null;
              final hasNav = hasRecords || hasSessions;

              if (constraints.maxWidth >= 460) {
                return Row(
                  children: [
                    if (hasFilter) buildFilterButton(expand: false),
                    const Spacer(),
                    if (hasRecords) buildRecordsButton(expand: false),
                    if (hasRecords && hasSessions) const SizedBox(width: 8),
                    if (hasSessions) buildSessionsButton(expand: false),
                  ],
                );
              }

              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (hasFilter) ...[
                    buildFilterButton(expand: true),
                    if (hasNav) const SizedBox(height: 8),
                  ],
                  if (hasNav)
                    Row(
                      children: [
                        if (hasRecords)
                          Expanded(child: buildRecordsButton(expand: true)),
                        if (hasRecords && hasSessions) const SizedBox(width: 8),
                        if (hasSessions)
                          Expanded(child: buildSessionsButton(expand: true)),
                      ],
                    ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

class _FooterActionButton extends StatelessWidget {
  const _FooterActionButton({
    required this.icon,
    required this.label,
    required this.style,
    required this.expand,
    required this.onTap,
    this.active = false,
  });

  final IconData icon;
  final String label;
  final _FooterButtonStyle style;
  final bool expand;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final (bg, fg, borderColor, weight) = switch (style) {
      _FooterButtonStyle.primary => (
          c.textPrimary,
          c.card,
          Colors.transparent,
          FontWeight.w600,
        ),
      _FooterButtonStyle.secondary => (
          c.card,
          c.textPrimary,
          c.border,
          FontWeight.w500,
        ),
      _FooterButtonStyle.filter => active
          ? (
              c.primarySoft,
              c.primary,
              c.primary.withValues(alpha: 0.35),
              FontWeight.w600,
            )
          : (
              c.surfaceSubtle,
              c.textPrimary,
              c.hairline,
              FontWeight.w500,
            ),
    };

    return SizedBox(
      height: 38,
      child: Material(
        color: bg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          side: BorderSide(color: borderColor),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Row(
              mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 15, color: fg),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: weight,
                      color: fg,
                      height: 1.1,
                    ),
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
