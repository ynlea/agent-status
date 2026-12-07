import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../common/model_icon.dart';

/// 抽屉顶部 4 格核心指标条（词元、费用/缓存省钱、缓存命中、调用次数）。
class InsightKpiStrip extends StatelessWidget {
  const InsightKpiStrip({
    super.key,
    required this.metrics,
    this.compareMetrics,
    this.compareLabel = '较基线',
  });

  final UsageMetrics metrics;
  final UsageMetrics? compareMetrics;
  final String compareLabel;

  String? _pctBadge(num? curr, num? prev) {
    if (curr == null || prev == null || prev <= 0) return null;
    final pct = ((curr - prev) / prev * 100).round();
    if (pct == 0) return '持平';
    return '${pct > 0 ? '+' : ''}$pct%';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final hit = metrics.effectiveCacheHitRate;
    final saved = metrics.cacheSavedUsd;

    final tiles = [
      _KpiTileData(
        label: '词元总量',
        value: formatTokens(metrics.realUsage, empty: '0'),
        sub: compareMetrics != null
            ? (_pctBadge(metrics.realUsage, compareMetrics!.realUsage) != null
                ? '$compareLabel ${_pctBadge(metrics.realUsage, compareMetrics!.realUsage)}'
                : '共 ${metrics.eventCount} 次调用')
            : '输出 ${formatTokens(metrics.outputTotal, empty: '0')}',
        accent: c.primary,
      ),
      _KpiTileData(
        label: '估算花费',
        value: formatUsd(metrics.estimatedCostUsd, priced: metrics.priced),
        sub: (saved != null && saved > 0)
            ? '缓存省 ${formatUsd(saved)}'
            : (metrics.priced ? '按定价表估算' : '含未定价调用'),
        accent: c.working,
      ),
      _KpiTileData(
        label: '缓存命中率',
        value: formatPercent(hit),
        sub: metrics.cacheHitTokens > 0
            ? '命中 ${formatTokens(metrics.cacheHitTokens, empty: '0')}'
            : '暂无缓存命中',
        accent: c.cacheRateColor(hit),
      ),
      _KpiTileData(
        label: '调用次数',
        value: formatCompactInt(metrics.eventCount),
        sub: metrics.eventCount > 0
            ? '均 ${(metrics.realUsage / metrics.eventCount).round() >= 1000 ? formatTokens((metrics.realUsage / metrics.eventCount).round()) : (metrics.realUsage / metrics.eventCount).round()}/次'
            : '暂无调用',
        accent: c.textPrimary,
      ),
    ];

    return LayoutBuilder(
      builder: (context, constraints) {
        final cols = constraints.maxWidth >= 520 ? 4 : 2;
        if (cols == 4) {
          return Row(
            children: [
              for (var i = 0; i < tiles.length; i++) ...[
                if (i > 0) const SizedBox(width: 10),
                Expanded(child: _KpiTile(data: tiles[i])),
              ],
            ],
          );
        }
        return Column(
          children: [
            Row(
              children: [
                Expanded(child: _KpiTile(data: tiles[0])),
                const SizedBox(width: 10),
                Expanded(child: _KpiTile(data: tiles[1])),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(child: _KpiTile(data: tiles[2])),
                const SizedBox(width: 10),
                Expanded(child: _KpiTile(data: tiles[3])),
              ],
            ),
          ],
        );
      },
    );
  }
}

class _KpiTileData {
  const _KpiTileData({
    required this.label,
    required this.value,
    required this.sub,
    required this.accent,
  });

  final String label;
  final String value;
  final String sub;
  final Color accent;
}

class _KpiTile extends StatelessWidget {
  const _KpiTile({required this.data});

  final _KpiTileData data;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(color: c.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            data.label,
            style: TextStyle(fontSize: 11.5, color: c.textTertiary),
          ),
          const SizedBox(height: 5),
          Text(
            data.value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 17,
              fontWeight: FontWeight.w700,
              color: data.accent,
              fontFeatures: kTabularFigures,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            data.sub,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11,
              color: c.textSecondary,
              fontFeatures: kTabularFigures,
            ),
          ),
        ],
      ),
    );
  }
}

/// 响应速度与全站/全天均值对比条（突出 TTFT 首字延时与 TPS 生成速度）。
class InsightSpeedCompareStrip extends StatelessWidget {
  const InsightSpeedCompareStrip({
    super.key,
    required this.metrics,
    this.baseline,
    this.baselineLabel = '全站均值',
  });

  final UsageMetrics metrics;
  final UsageMetrics? baseline;
  final String baselineLabel;

  @override
  Widget build(BuildContext context) {
    final hasTtft = (metrics.avgTtftMs ?? 0) > 0;
    final hasTps = (metrics.avgTps ?? 0) > 0;
    if (!hasTtft && !hasTps) return const SizedBox.shrink();

    final c = context.qingya;

    Widget buildDeltaBadge({
      required double curr,
      required double? base,
      required bool lowerIsBetter,
    }) {
      if (base == null || base <= 0) return const SizedBox.shrink();
      final pct = ((curr - base) / base * 100).round();
      if (pct.abs() < 2) {
        return _TinyPill(
          text: '接近$baselineLabel',
          fg: c.textSecondary,
          bg: c.surfaceSubtle,
        );
      }
      final faster = lowerIsBetter ? pct < 0 : pct > 0;
      final label = faster
          ? '比$baselineLabel快 ${pct.abs()}%'
          : '比$baselineLabel慢 ${pct.abs()}%';
      return _TinyPill(
        text: label,
        fg: faster ? c.done : c.working,
        bg: faster ? c.doneSoft : c.workingSoft,
      );
    }

    return DashboardCard(
      title: '响应体感',
      trailing: metrics.tpsMode.isNotEmpty
          ? Text(
              formatTpsModeLabel(metrics.tpsMode),
              style: TextStyle(fontSize: 11.5, color: c.textTertiary),
            )
          : null,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final twoCol = constraints.maxWidth >= 420;
          final ttftBox = hasTtft
              ? _SpeedSubBox(
                  title: '首字延时',
                  mainValue: formatTtftMs(metrics.avgTtftMs),
                  detail: [
                    if ((metrics.p50TtftMs ?? 0) > 0)
                      '中位 ${formatTtftMs(metrics.p50TtftMs)}',
                    if ((metrics.p90TtftMs ?? 0) > 0)
                      '90分位 ${formatTtftMs(metrics.p90TtftMs)}',
                  ].join(' · '),
                  badge: buildDeltaBadge(
                    curr: metrics.avgTtftMs!.toDouble(),
                    base: baseline?.avgTtftMs?.toDouble(),
                    lowerIsBetter: true,
                  ),
                )
              : null;

          final tpsBox = hasTps
              ? _SpeedSubBox(
                  title: '生成速度',
                  mainValue: formatTps(metrics.avgTps),
                  detail: (metrics.peakTps ?? 0) > 0
                      ? '峰值 ${formatTps(metrics.peakTps)}'
                      : '样本 ${metrics.tpsCount} 次',
                  badge: buildDeltaBadge(
                    curr: metrics.avgTps!,
                    base: baseline?.avgTps,
                    lowerIsBetter: false,
                  ),
                )
              : null;

          if (ttftBox != null && tpsBox != null && twoCol) {
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: ttftBox),
                const SizedBox(width: 12),
                Expanded(child: tpsBox),
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (ttftBox != null) ttftBox,
              if (ttftBox != null && tpsBox != null) const SizedBox(height: 10),
              if (tpsBox != null) tpsBox,
            ],
          );
        },
      ),
    );
  }
}

class _SpeedSubBox extends StatelessWidget {
  const _SpeedSubBox({
    required this.title,
    required this.mainValue,
    required this.detail,
    required this.badge,
  });

  final String title;
  final String mainValue;
  final String detail;
  final Widget badge;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: c.surfaceSubtle,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, color: c.textSecondary),
                ),
              ),
              const SizedBox(width: 8),
              badge,
            ],
          ),
          const SizedBox(height: 6),
          Text(
            mainValue,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: c.textPrimary,
              fontFeatures: kTabularFigures,
            ),
          ),
          if (detail.isNotEmpty) ...[
            const SizedBox(height: 3),
            Text(
              detail,
              style: TextStyle(
                fontSize: 11,
                color: c.textTertiary,
                fontFeatures: kTabularFigures,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 模型档案卡：展示厂商、发布时间、上下文上限、能力标签与完整阶梯单价表。
class ModelProfileCard extends StatelessWidget {
  const ModelProfileCard({
    super.key,
    required this.info,
  });

  final ModelPriceInfo info;

  static String _providerLabel(String raw) => switch (raw.toLowerCase()) {
        'anthropic' => 'Anthropic',
        'openai' => 'OpenAI',
        'google' => 'Google',
        'deepseek' => 'DeepSeek',
        'moonshot' => 'Moonshot',
        'qwen' => 'Qwen',
        'zhipu' => '智谱 GLM',
        'xai' => 'xAI',
        'mistral' => 'Mistral',
        'meta' => 'Meta',
        '' => '公开模型',
        _ => raw,
      };

  static String _sourceLabel(String raw) => switch (raw.toLowerCase()) {
        'override' => '官方锁定价',
        'litellm' => 'LiteLLM 同步',
        'openrouter' => 'OpenRouter 同步',
        'bundled' => '内置公开价',
        _ => raw.isEmpty ? '定价表' : raw,
      };

  static String _capLabel(String cap) => switch (cap.toLowerCase()) {
        'reasoning' => '深度推理',
        'vision' => '视觉理解',
        'tools' => '工具调用',
        'caching' => '提示词缓存',
        _ => cap,
      };

  String _fmtPerM(double v) {
    if (v <= 0) return '—';
    if (v < 0.1) return '\$${v.toStringAsFixed(3)}';
    if (v == v.roundToDouble()) return '\$${v.toStringAsFixed(0)}';
    return '\$${v.toStringAsFixed(2)}';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final priceCells = <(String, String)>[
      ('输入单价', _fmtPerM(info.inputPerM)),
      ('输出单价', _fmtPerM(info.outputPerM)),
      ('缓存读取', _fmtPerM(info.cacheReadPerM)),
      ('缓存写入', _fmtPerM(info.cacheWritePerM)),
      if (info.cacheWrite1hPerM > 0) ('1h 缓存写', _fmtPerM(info.cacheWrite1hPerM)),
    ];

    return DashboardCard(
      title: '模型档案与定价',
      subtitle: '单价单位：美元 / 百万词元',
      trailing: _TinyPill(
        text: _sourceLabel(info.source),
        fg: c.primary,
        bg: c.primarySoft,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 基础规格行：厂商 / 发布时间 / 上下文窗口 / 最大输出
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (info.provider.isNotEmpty)
                _MetaBadge(
                  icon: Icons.apartment_rounded,
                  leading: ModelIcon(
                    model: '${info.provider}/${info.modelId}',
                    size: 14,
                  ),
                  label: _providerLabel(info.provider),
                ),
              if (info.releasedAt.isNotEmpty)
                _MetaBadge(
                  icon: Icons.event_available_rounded,
                  label: '发布 ${info.releasedAt}',
                ),
              if (info.contextWindow > 0)
                _MetaBadge(
                  icon: Icons.memory_rounded,
                  label: '上下文 ${formatTokens(info.contextWindow)}',
                ),
              if (info.maxOutputTokens > 0)
                _MetaBadge(
                  icon: Icons.output_rounded,
                  label: '最大输出 ${formatTokens(info.maxOutputTokens)}',
                ),
              if (info.deprecationDate.isNotEmpty)
                _MetaBadge(
                  icon: Icons.warning_amber_rounded,
                  label: '弃用 ${info.deprecationDate}',
                  highlight: c.working,
                ),
            ],
          ),
          if (info.capabilities.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final cap in info.capabilities)
                  _TinyPill(
                    text: _capLabel(cap),
                    fg: c.textSecondary,
                    bg: c.surfaceSubtle,
                  ),
              ],
            ),
          ],
          const SizedBox(height: 12),
          // 常规单价网格（窄屏两列等宽铺满，宽屏紧凑卡片流式排列）
          LayoutBuilder(
            builder: (context, constraints) {
              final cellWidth = constraints.maxWidth < 360
                  ? ((constraints.maxWidth - 8) / 2).clamp(96.0, 200.0)
                  : 112.0;
              return Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final cell in priceCells)
                    Container(
                      width: cellWidth,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: c.surfaceSubtle,
                        borderRadius: BorderRadius.circular(QingyaRadius.sm),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            cell.$1,
                            style: TextStyle(
                              fontSize: 11,
                              color: c.textTertiary,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            cell.$2,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                              color: c.textPrimary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              );
            },
          ),
          if (info.hasLongContextTier) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
              decoration: BoxDecoration(
                color: c.workingSoft,
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
              ),
              child: Text(
                '超长上下文（>${formatTokens(info.longContextThreshold)}）：输入 ${_fmtPerM(info.inputAbovePerM)} · 输出 ${_fmtPerM(info.outputAbovePerM)}${info.cacheReadAbovePerM > 0 ? ' · 缓存读 ${_fmtPerM(info.cacheReadAbovePerM)}' : ''}',
                style: TextStyle(
                  fontSize: 11.5,
                  color: c.textPrimary,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 替代模型账单试算卡：用当前真实词元明细实时换算若改用其他模型需花费多少美元。
class ModelWhatIfCalculatorCard extends StatefulWidget {
  const ModelWhatIfCalculatorCard({
    super.key,
    required this.currentMetrics,
    required this.candidates,
    this.tiers = const [],
    this.cacheWrite1hTokens = 0,
  });

  final UsageMetrics currentMetrics;
  final List<ModelPriceInfo> candidates;
  final List<UsagePromptTierStat> tiers;
  final int cacheWrite1hTokens;

  @override
  State<ModelWhatIfCalculatorCard> createState() =>
      _ModelWhatIfCalculatorCardState();
}

class _ModelWhatIfCalculatorCardState extends State<ModelWhatIfCalculatorCard> {
  int _selectedIdx = 0;

  @override
  Widget build(BuildContext context) {
    if (widget.candidates.isEmpty || widget.currentMetrics.realUsage <= 0) {
      return const SizedBox.shrink();
    }
    final c = context.qingya;
    final idx = _selectedIdx.clamp(0, widget.candidates.length - 1);
    final alt = widget.candidates[idx];

    final actual = widget.currentMetrics.estimatedCostUsd ?? 0;
    final altCost = alt.estimateCostUsd(
      widget.currentMetrics,
      tiers: widget.tiers,
      cacheWrite1hTokens: widget.cacheWrite1hTokens,
    );
    final diff = altCost - actual;
    final cheaper = diff < -0.0001;
    final moreExpensive = diff > 0.0001;
    final pct = actual > 0 ? (diff / actual * 100).round() : 0;

    return DashboardCard(
      title: '替代模型账单试算',
      subtitle: '按你本次真实词元构成换算',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (var i = 0; i < widget.candidates.length; i++) ...[
                  if (i > 0) const SizedBox(width: 6),
                  ChoiceChip(
                    label: Text(
                      widget.candidates[i].title,
                      style: const TextStyle(fontSize: 12),
                    ),
                    selected: i == idx,
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    onSelected: (_) => setState(() => _selectedIdx = i),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: c.surfaceSubtle,
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
            ),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final titleText = Text(
                  '如果换成 ${alt.title}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: c.textSecondary),
                );
                final priceLine = Wrap(
                  spacing: 8,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      formatUsd(altCost),
                      style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w700,
                        color: c.textPrimary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                    Text(
                      '当前 ${formatUsd(actual, priced: widget.currentMetrics.priced)}',
                      style: TextStyle(
                        fontSize: 12,
                        color: c.textTertiary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ],
                );
                final diffPill = actual > 0
                    ? _TinyPill(
                        text: cheaper
                            ? '可省 ${formatUsd(-diff)} (${pct.abs()}%)'
                            : moreExpensive
                                ? '多花 ${formatUsd(diff)} (+$pct%)'
                                : '费用接近',
                        fg: cheaper
                            ? c.done
                            : moreExpensive
                                ? c.working
                                : c.textSecondary,
                        bg: cheaper
                            ? c.doneSoft
                            : moreExpensive
                                ? c.workingSoft
                                : c.card,
                      )
                    : null;

                if (constraints.maxWidth >= 340) {
                  return Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            titleText,
                            const SizedBox(height: 4),
                            priceLine,
                          ],
                        ),
                      ),
                      if (diffPill != null) ...[
                        const SizedBox(width: 10),
                        diffPill,
                      ],
                    ],
                  );
                }

                // 手机窄屏上下排布，避免右侧差额胶囊与主价格行发生横向溢出。
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    titleText,
                    const SizedBox(height: 4),
                    priceLine,
                    if (diffPill != null) ...[
                      const SizedBox(height: 8),
                      diffPill,
                    ],
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// 渠道效率体检卡（会话数、均轮次、均时长、子代理消耗占比、缓存异常次数）。
class AgentHealthCard extends StatelessWidget {
  const AgentHealthCard({
    super.key,
    required this.extra,
  });

  final UsageInsightExtra extra;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final subShare = extra.subagentShare ?? 0;
    final anomalies = extra.cacheAnomalyCount;

    return DashboardCard(
      title: '工具效率体检',
      trailing: _TinyPill(
        text: anomalies > 0 ? '缓存异常 $anomalies 次' : '缓存稳定',
        fg: anomalies > 0 ? c.working : c.done,
        bg: anomalies > 0 ? c.workingSoft : c.doneSoft,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _StatChip(label: '会话数', value: '${extra.sessionCount}'),
              _StatChip(
                label: '平均轮次',
                value: extra.avgSessionTurns > 0
                    ? '${extra.avgSessionTurns.toStringAsFixed(1)} 轮'
                    : '—',
              ),
              _StatChip(
                label: '平均耗时',
                value: formatDurationSeconds(extra.avgSessionDurationSec),
              ),
              _StatChip(
                label: '活跃天数',
                value: '${extra.activeDays} 天',
              ),
            ],
          ),
          if (extra.subagentTokens > 0) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                Text(
                  '子代理消耗占比',
                  style: TextStyle(fontSize: 12, color: c.textSecondary),
                ),
                const Spacer(),
                Text(
                  '${formatTokens(extra.subagentTokens)} · ${(subShare * 100).toStringAsFixed(1)}%',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: SizedBox(
                height: 6,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ColoredBox(color: c.surfaceSubtle),
                    FractionallySizedBox(
                      alignment: Alignment.centerLeft,
                      widthFactor: subShare.clamp(0.02, 1.0),
                      child: ColoredBox(color: c.agentOpencode),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 项目研发账单摘要卡（完整路径可复制、活跃天数、最深上下文深度）。
class ProjectBillMetaCard extends StatelessWidget {
  const ProjectBillMetaCard({
    super.key,
    required this.extra,
  });

  final UsageInsightExtra extra;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return DashboardCard(
      title: '项目概况',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (extra.projectPath.isNotEmpty) ...[
            InkWell(
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              onTap: () {
                Clipboard.setData(ClipboardData(text: extra.projectPath));
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('已复制项目路径'),
                    duration: Duration(milliseconds: 1400),
                  ),
                );
              },
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: c.surfaceSubtle,
                  borderRadius: BorderRadius.circular(QingyaRadius.sm),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.folder_outlined,
                      size: 15,
                      color: c.textTertiary,
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        extra.projectPath,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: c.textSecondary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Icon(Icons.copy_rounded, size: 13, color: c.textTertiary),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 10),
          ],
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _StatChip(label: '会话数', value: '${extra.sessionCount}'),
              _StatChip(label: '活跃天数', value: '${extra.activeDays} 天'),
              if (extra.maxContextTokens > 0)
                _StatChip(
                  label: '最深上下文',
                  value: formatTokens(extra.maxContextTokens),
                ),
              if (extra.cacheAnomalyCount > 0)
                _StatChip(
                  label: '缓存异常',
                  value: '${extra.cacheAnomalyCount} 次',
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 设备工作站状态卡。
class MachineProfileCard extends StatelessWidget {
  const MachineProfileCard({
    super.key,
    required this.extra,
  });

  final UsageInsightExtra extra;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final online = extra.online == true;
    return DashboardCard(
      title: '工作站状态',
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: online ? c.online : c.offline,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 5),
          Text(
            online ? '在线' : '离线',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: online ? c.online : c.textTertiary,
            ),
          ),
        ],
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          if (extra.platform.isNotEmpty)
            _StatChip(
              label: '系统',
              value: extra.arch.isNotEmpty
                  ? '${platformDisplayName(extra.platform)} · ${extra.arch}'
                  : platformDisplayName(extra.platform),
            ),
          if (extra.version.isNotEmpty)
            _StatChip(
              label: '监测端版本',
              value: _formatMachineVersion(extra.version),
            ),
          if (extra.lastSeen != null)
            _StatChip(label: '最近上报', value: formatRelativeTime(extra.lastSeen)),
          _StatChip(label: '会话数', value: '${extra.sessionCount}'),
          _StatChip(label: '活跃天数', value: '${extra.activeDays} 天'),
        ],
      ),
    );
  }
}

/// 周期异动三因子归因卡（调用频次 × 单次平均词元 × 缓存命中率）。
class MoverAttributionCard extends StatelessWidget {
  const MoverAttributionCard({
    super.key,
    required this.factors,
  });

  final UsageMoverFactors factors;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;

    String fmtDeltaPct(double? v) {
      if (v == null) return '新增';
      final r = v.round();
      if (r == 0) return '0%';
      return '${r > 0 ? '+' : ''}$r%';
    }

    String fmtDeltaPP(double? v) {
      if (v == null) return '—';
      if (v.abs() < 0.1) return '持平';
      return '${v > 0 ? '+' : ''}${v.toStringAsFixed(1)}pp';
    }

    final tiles = [
      (
        '调用频次',
        '${factors.eventsPrev} → ${factors.eventsCurr} 次',
        fmtDeltaPct(factors.eventsDeltaPct),
        (factors.eventsDeltaPct ?? 0) >= 0 ? c.trendUp : c.trendDown,
      ),
      (
        '单次平均词元',
        '${formatTokens(factors.tokensPerEventPrev.round(), empty: '0')} → ${formatTokens(factors.tokensPerEventCurr.round(), empty: '0')}',
        fmtDeltaPct(factors.tokensPerEventDeltaPct),
        (factors.tokensPerEventDeltaPct ?? 0) >= 0 ? c.trendUp : c.trendDown,
      ),
      (
        '缓存命中率',
        '${formatPercent(factors.cacheRatePrev)} → ${formatPercent(factors.cacheRateCurr)}',
        fmtDeltaPP(factors.cacheRateDeltaPP),
        (factors.cacheRateDeltaPP ?? 0) >= 0 ? c.done : c.working,
      ),
    ];

    return DashboardCard(
      title: '涨跌三因子归因',
      trailing: factors.primaryDriver.isNotEmpty
          ? _TinyPill(
              text: factors.primaryDriver,
              fg: c.primary,
              bg: c.primarySoft,
            )
          : null,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final threeCol = constraints.maxWidth >= 460;
          Widget buildTile((String, String, String, Color) t) {
            return Container(
              padding: const EdgeInsets.all(11),
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        t.$1,
                        style: TextStyle(fontSize: 11.5, color: c.textSecondary),
                      ),
                      const Spacer(),
                      Text(
                        t.$3,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: t.$4,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  Text(
                    t.$2,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: c.textPrimary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ],
              ),
            );
          }

          if (threeCol) {
            return Row(
              children: [
                for (var i = 0; i < tiles.length; i++) ...[
                  if (i > 0) const SizedBox(width: 8),
                  Expanded(child: buildTile(tiles[i])),
                ],
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < tiles.length; i++) ...[
                if (i > 0) const SizedBox(height: 8),
                buildTile(tiles[i]),
              ],
            ],
          );
        },
      ),
    );
  }
}

class _MetaBadge extends StatelessWidget {
  const _MetaBadge({
    required this.icon,
    required this.label,
    this.leading,
    this.highlight,
  });

  final IconData icon;
  final String label;
  final Widget? leading;
  final Color? highlight;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final fg = highlight ?? c.textSecondary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: highlight != null
            ? highlight!.withValues(alpha: 0.12)
            : c.surfaceSubtle,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          leading ?? Icon(icon, size: 13, color: fg),
          const SizedBox(width: 5),
          Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w500,
              color: fg,
              fontFeatures: kTabularFigures,
            ),
          ),
        ],
      ),
    );
  }
}

class _StatChip extends StatelessWidget {
  const _StatChip({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: c.surfaceSubtle,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: TextStyle(fontSize: 10.5, color: c.textTertiary),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: c.textPrimary,
              fontFeatures: kTabularFigures,
            ),
          ),
        ],
      ),
    );
  }
}

String _formatMachineVersion(String raw) {
  final v = raw.trim();
  if (v.isEmpty) return v;
  if (v.startsWith('v') || v.startsWith('V') || v.toLowerCase() == 'dev') {
    return v;
  }
  return 'v$v';
}

class _TinyPill extends StatelessWidget {
  const _TinyPill({
    required this.text,
    required this.fg,
    required this.bg,
  });

  final String text;
  final Color fg;
  final Color bg;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: fg,
          fontFeatures: kTabularFigures,
        ),
      ),
    );
  }
}
