import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/prefs/settings_store.dart';
import '../../data/repo/quota_repository.dart';
import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import 'common/agent_icon.dart';
import 'common/dashboard_card.dart';
import 'common/glass_surface.dart';
import 'common/interactive_stat_tiles.dart';

/// 跳转到独立的订阅额度页（桌面端走侧栏分支，手机端推入顶层页）。
void navigateToQuotas(BuildContext context) {
  if (isWideLayout(context)) {
    context.go('/quotas');
  } else {
    context.push('/mobile-quotas');
  }
}

/// 手机端顶栏统一的订阅额度图标入口（存在低额度或登录过期时自动亮起红点提醒）。
class QuotaHeaderIconButton extends ConsumerWidget {
  const QuotaHeaderIconButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final hiddenQuotaAgents = ref.watch(
      settingsProvider.select((s) => s.quotaHiddenAgents),
    );
    final hasAlert = ref.watch(
      quotaRepositoryProvider.select(
        (q) => q.lowOrExpired(hiddenAgents: hiddenQuotaAgents).isNotEmpty,
      ),
    );
    return QingyaHeaderIconButton(
      icon: Icons.donut_large_rounded,
      tooltip: '订阅额度',
      badgeDot: hasAlert,
      badgeColor: c.confirm,
      onTap: () => navigateToQuotas(context),
    );
  }
}

/// 桌面端顶栏「订阅额度」胶囊入口（存在低额度或登录过期时亮起提示圆点）。
class QuotaHeaderPillButton extends ConsumerWidget {
  const QuotaHeaderPillButton({
    super.key,
    required this.onTap,
  });

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final hiddenQuotaAgents = ref.watch(
      settingsProvider.select((s) => s.quotaHiddenAgents),
    );
    final hasAlert = ref.watch(
      quotaRepositoryProvider.select(
        (q) => q.lowOrExpired(hiddenAgents: hiddenQuotaAgents).isNotEmpty,
      ),
    );
    return Stack(
      clipBehavior: Clip.none,
      children: [
        QingyaHeaderActionPill(
          label: '订阅额度',
          icon: Icons.donut_large_outlined,
          onTap: onTap,
        ),
        if (hasAlert)
          Positioned(
            right: -1,
            top: -1,
            child: IgnorePointer(
              child: Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  color: c.confirm,
                  shape: BoxShape.circle,
                  border: Border.all(color: c.card, width: 1.2),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// 打开单个代理订阅额度的明细弹层（支持远程触发即时刷新）。
Future<void> showQuotaDetailSheet({
  required BuildContext context,
  required WidgetRef ref,
  required MergedAgentQuota merged,
  required DateTime now,
}) async {
  final refreshTarget = merged.onlineSource;
  await showQingyaAdaptiveSheet<void>(
    context: context,
    desktopMaxWidth: 500,
    builder: (ctx) {
      return _QuotaDetailSheet(
        merged: merged,
        now: now,
        onTriggerRefresh: refreshTarget != null
            ? () async {
                Navigator.of(ctx).pop();
                await ref
                    .read(quotaRepositoryProvider.notifier)
                    .triggerRemoteRefresh(
                      refreshTarget.machineId,
                      agent: refreshTarget.agent,
                    );
              }
            : null,
      );
    },
  );
}

String formatQuotaCountdown(DateTime? resetsAt, DateTime now, {String fallback = ''}) {
  if (resetsAt == null) return fallback;
  final diff = resetsAt.difference(now);
  if (diff.inSeconds <= 0) return '即将重置';
  final days = diff.inDays;
  final hours = diff.inHours % 24;
  final mins = diff.inMinutes % 60;
  if (days > 0) {
    return hours > 0 ? '${days}天${hours}小时后重置' : '${days}天后重置';
  }
  if (hours > 0) {
    return mins > 0 ? '${hours}小时${mins}分后重置' : '${hours}小时后重置';
  }
  return '${mins > 0 ? mins : 1}分钟后重置';
}

String _formatQuotaCapturedAge(DateTime? capturedAt, DateTime now) {
  if (capturedAt == null) return '';
  final diff = now.difference(capturedAt);
  if (diff.inSeconds < 60) return '刚刚更新';
  if (diff.inMinutes < 60) return '${diff.inMinutes}分钟前';
  if (diff.inHours < 24) return '${diff.inHours}小时前';
  return '${diff.inDays}天前';
}

Color _quotaBarColor(QingyaPalette c, double remainingPct) {
  if (remainingPct < 15) return c.confirm;
  if (remainingPct < 35) return c.working;
  return c.done;
}

String _statusBadgeLabel(AgentQuotaSnapshot s) {
  if (s.isAuthExpired) return '登录过期';
  if (s.isRateLimited) return '已限流';
  if (!s.machineOnline) return '设备离线';
  if (s.status == 'stale') return '缓存';
  if (s.status == 'error') return '异常';
  return '';
}

/// 用量页顶部的「订阅额度」主展示区：
/// - 默认只展示已登录且存在额度数据的代理；没有任何已登录代理时完全隐藏不占空间。
/// - 同一账号在多台设备登录时自动合并去重并取最新快照。
class SubscriptionQuotaSection extends ConsumerStatefulWidget {
  const SubscriptionQuotaSection({
    super.key,
    this.machineId,
    this.agent,
  });

  final String? machineId;
  final String? agent;

  @override
  ConsumerState<SubscriptionQuotaSection> createState() =>
      _SubscriptionQuotaSectionState();
}

class _SubscriptionQuotaSectionState
    extends ConsumerState<SubscriptionQuotaSection> {
  Timer? _clockTimer;
  DateTime _now = DateTime.now();

  @override
  void initState() {
    super.initState();
    _clockTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() => _now = DateTime.now());
    });
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    super.dispose();
  }

  Future<void> _showQuotaDetail(MergedAgentQuota merged) async {
    await showQuotaDetailSheet(
      context: context,
      ref: ref,
      merged: merged,
      now: _now,
    );
  }

  @override
  Widget build(BuildContext context) {
    final quotaState = ref.watch(quotaRepositoryProvider);
    final hiddenAgents = ref.watch(
      settingsProvider.select((s) => s.quotaHiddenAgents),
    );
    final hiddenSet = {
      for (final a in hiddenAgents)
        if (a.trim().isNotEmpty) a.trim().toLowerCase(),
    };
    final mid = (widget.machineId ?? '').trim();
    final ag = (widget.agent ?? '').trim().toLowerCase();

    final filtered = quotaState.quotas.where((q) {
      if (mid.isNotEmpty && q.machineId != mid) return false;
      if (ag.isNotEmpty && q.agent != ag) return false;
      if (hiddenSet.contains(q.agent.trim().toLowerCase())) return false;
      return true;
    }).toList();

    // 没有任何已登录代理额度时静默隐藏，避免出现空白占位区。
    if (filtered.isEmpty) {
      return const SizedBox.shrink();
    }

    final mergedList = mergeQuotasForDisplay(filtered);
    final c = context.qingya;
    final viewport = viewportOf(context);
    final wide = viewport != QingyaViewport.compact;

    return Padding(
      padding: EdgeInsets.only(bottom: wide ? 18 : 14),
      child: DashboardCard(
        title: '订阅额度',
        subtitle: '仅显示已登录的 ${mergedList.length} 个代理账号 · 倒计时本地实时计算',
        trailing: IconButton(
          tooltip: '刷新额度',
          visualDensity: VisualDensity.compact,
          icon: quotaState.loading
              ? SizedBox(
                  width: 15,
                  height: 15,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: c.textSecondary,
                  ),
                )
              : Icon(Icons.refresh_rounded, size: 18, color: c.textSecondary),
          onPressed: quotaState.loading
              ? null
              : () => ref.read(quotaRepositoryProvider.notifier).refresh(),
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final maxW = constraints.maxWidth;
            final cols = maxW >= 960 ? 3 : (maxW >= 600 ? 2 : 1);
            const gap = 12.0;
            final cardW = cols == 1
                ? maxW
                : (maxW - gap * (cols - 1)) / cols;
            return Wrap(
              spacing: gap,
              runSpacing: gap,
              children: [
                for (final item in mergedList)
                  SizedBox(
                    width: cardW,
                    child: AgentQuotaTile(
                      merged: item,
                      now: _now,
                      onTap: () => unawaited(_showQuotaDetail(item)),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class AgentQuotaTile extends StatefulWidget {
  const AgentQuotaTile({
    super.key,
    required this.merged,
    required this.now,
    required this.onTap,
    this.elevated = false,
  });

  final MergedAgentQuota merged;
  final DateTime now;
  final VoidCallback onTap;

  /// 为 true 时以独立轻芽卡片形态呈现（用于订阅额度页网格，消除框套框）；
  /// 为 false 时保持轻嵌入式底块（用于用量页与设备详情内嵌）。
  final bool elevated;

  @override
  State<AgentQuotaTile> createState() => _AgentQuotaTileState();
}

class _AgentQuotaTileState extends State<AgentQuotaTile> {
  bool _showIdle = false;
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final snap = widget.merged.primary;
    final agentColor = c.agentColor(snap.agent);
    final badge = _statusBadgeLabel(snap);
    final activeBuckets = snap.activeBuckets;
    final idleBuckets = snap.idleBuckets;
    final shownBuckets = _showIdle ? snap.buckets : activeBuckets;
    final machines = widget.merged.machineNames;
    final accountLabel = widget.merged.accountLabel;
    final planTier = widget.merged.planTier;

    double? minRem;
    for (final b in snap.buckets) {
      final r = b.effectiveRemainingPct;
      if (r != null && (minRem == null || r < minRem)) {
        minRem = r;
      }
    }
    final isCritical =
        snap.isAuthExpired || snap.isRateLimited || (minRem != null && minRem < 15);
    final isWarning = !isCritical &&
        (!snap.isHealthy || (minRem != null && minRem < 35));
    final Color? topAccent = !widget.elevated
        ? null
        : (isCritical
            ? c.confirm
            : (isWarning
                ? c.working.withValues(alpha: 0.92)
                : c.done.withValues(alpha: 0.55)));

    final radius =
        BorderRadius.circular(widget.elevated ? QingyaRadius.md : QingyaRadius.sm);
    final cardBg = widget.elevated
        ? (isCritical
            ? Color.lerp(c.card, c.confirm, c.isDark ? 0.06 : 0.025)!
            : c.card)
        : c.surfaceSubtle.withValues(alpha: c.isDark ? 0.55 : 0.7);
    final idleBorder = isCritical
        ? c.confirm.withValues(alpha: c.isDark ? 0.42 : 0.32)
        : (isWarning && widget.elevated
            ? c.working.withValues(alpha: c.isDark ? 0.34 : 0.24)
            : c.hairline);
    final hoverBorder = isCritical
        ? c.confirm.withValues(alpha: 0.52)
        : c.cardHoverBorder;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: QingyaTapScale(
        onTap: widget.onTap,
        pressedScale: 0.985,
        child: AnimatedContainer(
          duration: QingyaMotion.duration(context, QingyaMotion.micro),
          curve: QingyaMotion.enterCurve,
          decoration: BoxDecoration(
            color: cardBg,
            borderRadius: radius,
            border: Border.all(
              color: _hovered ? hoverBorder : idleBorder,
            ),
            boxShadow: widget.elevated
                ? (_hovered ? c.cardHoverShadow : c.cardShadow)
                : null,
          ),
          clipBehavior: Clip.antiAlias,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              hoverColor: c.surfaceSubtle.withValues(alpha: 0.34),
              onTap: widget.onTap,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (topAccent != null)
                    SizedBox(
                      height: isCritical ? 2.2 : 1.8,
                      child: ColoredBox(color: topAccent),
                    ),
                  Padding(
                    padding: EdgeInsets.all(widget.elevated ? 15 : 13),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            AgentIcon(
                              agent: snap.agent,
                              size: 16,
                              framed: true,
                              frameSize: widget.elevated ? 30 : 26,
                              borderRadius: widget.elevated ? 8 : 7,
                            ),
                            const SizedBox(width: 9),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Flexible(
                                        child: Text(
                                          agentDisplayName(snap.agent),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize:
                                                widget.elevated ? 14 : 13.5,
                                            fontWeight: FontWeight.w600,
                                            color: c.textPrimary,
                                          ),
                                        ),
                                      ),
                                      if (planTier.isNotEmpty) ...[
                                        const SizedBox(width: 6),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6.5,
                                            vertical: 1.5,
                                          ),
                                          decoration: BoxDecoration(
                                            color: agentColor.withValues(
                                              alpha: c.isDark ? 0.18 : 0.11,
                                            ),
                                            borderRadius: BorderRadius.circular(
                                              QingyaRadius.pill,
                                            ),
                                          ),
                                          child: Text(
                                            planTier,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 10.5,
                                              fontWeight: FontWeight.w600,
                                              color: agentColor,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                  if (accountLabel.isNotEmpty ||
                                      machines.isNotEmpty) ...[
                                    const SizedBox(height: 2),
                                    Text(
                                      [
                                        if (accountLabel.isNotEmpty)
                                          accountLabel,
                                        if (machines.isNotEmpty)
                                          machines.length == 1
                                              ? machines.first
                                              : '${machines.first} 等${machines.length}台',
                                      ].join(' · '),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: c.textTertiary,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                            if (badge.isNotEmpty) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 7,
                                  vertical: 2.5,
                                ),
                                decoration: BoxDecoration(
                                  color: snap.isAuthExpired || snap.isRateLimited
                                      ? c.confirmSoft
                                      : c.workingSoft,
                                  borderRadius:
                                      BorderRadius.circular(QingyaRadius.pill),
                                ),
                                child: Text(
                                  badge,
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    color:
                                        snap.isAuthExpired || snap.isRateLimited
                                            ? c.confirm
                                            : c.working,
                                  ),
                                ),
                              ),
                            ] else if (widget.elevated) ...[
                              const SizedBox(width: 4),
                              AnimatedSlide(
                                offset: _hovered
                                    ? const Offset(0.14, 0)
                                    : Offset.zero,
                                duration: QingyaMotion.duration(
                                  context,
                                  QingyaMotion.micro,
                                ),
                                curve: QingyaMotion.enterCurve,
                                child: Icon(
                                  Icons.chevron_right_rounded,
                                  size: 16,
                                  color: _hovered
                                      ? c.textSecondary
                                      : c.textTertiary,
                                ),
                              ),
                            ],
                          ],
                        ),
                        if (snap.errorReason.isNotEmpty && !snap.isHealthy) ...[
                          const SizedBox(height: 9),
                          Text(
                            snap.errorReason,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: snap.isAuthExpired ? c.confirm : c.working,
                            ),
                          ),
                        ],
                        if (shownBuckets.isNotEmpty) ...[
                          SizedBox(height: widget.elevated ? 12 : 10),
                          const QingyaDashedDivider(),
                          SizedBox(height: widget.elevated ? 11 : 10),
                          for (var i = 0; i < shownBuckets.length; i++) ...[
                            if (i > 0) const SizedBox(height: 10),
                            _QuotaBucketBar(
                              bucket: shownBuckets[i],
                              now: widget.now,
                              muted: snap.isRateLimited ||
                                  snap.status == 'error' ||
                                  snap.status == 'stale',
                            ),
                          ],
                        ],
                        if (idleBuckets.isNotEmpty) ...[
                          const SizedBox(height: 10),
                          GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () => setState(() => _showIdle = !_showIdle),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 2),
                              child: Row(
                                children: [
                                  Icon(
                                    _showIdle
                                        ? Icons.expand_less_rounded
                                        : Icons.expand_more_rounded,
                                    size: 15,
                                    color: c.textTertiary,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    _showIdle
                                        ? '收起未消耗分组'
                                        : '另有 ${idleBuckets.length} 项未消耗（100%）',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: c.textTertiary,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _QuotaBucketBar extends StatelessWidget {
  const _QuotaBucketBar({
    required this.bucket,
    required this.now,
    this.muted = false,
  });

  final QuotaBucket bucket;
  final DateTime now;
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final rem = bucket.effectiveRemainingPct;
    final barColor = rem != null
        ? (muted ? c.textTertiary : _quotaBarColor(c, rem))
        : c.textTertiary;
    final expectedFrac = bucket.expectedRemainingFraction(now);
    final countdown = formatQuotaCountdown(
      bucket.resetsAt,
      now,
      fallback: bucket.resetText,
    );
    final title = bucket.group.isNotEmpty
        ? '${bucket.group} · ${bucket.windowTagZh}'
        : bucket.windowTagZh;

    return Opacity(
      opacity: bucket.idle ? 0.58 : (muted ? 0.78 : 1.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                    color: c.textSecondary,
                  ),
                ),
              ),
              if (countdown.isNotEmpty) ...[
                const SizedBox(width: 6),
                Text(
                  countdown,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ],
              const SizedBox(width: 8),
              QingyaRollingText(
                text: rem != null
                    ? '${rem.toStringAsFixed(rem % 1 == 0 ? 0 : 1)}%'
                    : '—',
                textAlign: TextAlign.right,
                style: qingyaMonoStyle(
                  size: 12,
                  weight: FontWeight.w700,
                  color: barColor,
                ),
              ),
            ],
          ),
          const SizedBox(height: 5.5),
          SizedBox(
            height: 8,
            child: Stack(
              clipBehavior: Clip.none,
              alignment: Alignment.centerLeft,
              children: [
                Container(
                  height: 5.5,
                  width: double.infinity,
                  decoration: BoxDecoration(
                    color: c.isDark
                        ? c.surfaceSubtle.withValues(alpha: 0.95)
                        : c.divider.withValues(alpha: 0.88),
                    borderRadius: BorderRadius.circular(QingyaRadius.pill),
                  ),
                  alignment: Alignment.centerLeft,
                  child: (rem == null || rem <= 0)
                      ? null
                      : FractionallySizedBox(
                          widthFactor: (rem / 100.0).clamp(0.03, 1.0),
                          child: Container(
                            height: 5.5,
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                colors: [
                                  barColor.withValues(alpha: 0.72),
                                  barColor,
                                ],
                              ),
                              borderRadius:
                                  BorderRadius.circular(QingyaRadius.pill),
                            ),
                          ),
                        ),
                ),
                // 匀速消耗参考刻度线：当前剩余低于该刻度线意味着消耗偏快。
                if (expectedFrac != null &&
                    expectedFrac > 0.02 &&
                    expectedFrac < 0.98)
                  Align(
                    alignment: Alignment(expectedFrac * 2 - 1, 0),
                    child: Tooltip(
                      message: '匀速消耗参考位置',
                      waitDuration: const Duration(milliseconds: 120),
                      child: Container(
                        width: 3,
                        height: 9,
                        decoration: BoxDecoration(
                          color: c.textPrimary.withValues(alpha: 0.75),
                          borderRadius: BorderRadius.circular(1.5),
                          border: Border.all(
                            color: c.card.withValues(alpha: 0.85),
                            width: 0.6,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _QuotaDetailSheet extends ConsumerStatefulWidget {
  const _QuotaDetailSheet({
    required this.merged,
    required this.now,
    this.onTriggerRefresh,
  });

  final MergedAgentQuota merged;
  final DateTime now;
  final Future<void> Function()? onTriggerRefresh;

  @override
  ConsumerState<_QuotaDetailSheet> createState() => _QuotaDetailSheetState();
}

class _QuotaDetailSheetState extends ConsumerState<_QuotaDetailSheet> {
  Map<String, QuotaWindowBucketUsage> _windowUsage = const {};
  bool _loadingUsage = true;

  @override
  void initState() {
    super.initState();
    unawaited(_loadWindowUsage());
  }

  Future<void> _loadWindowUsage() async {
    final data = await ref
        .read(quotaRepositoryProvider.notifier)
        .fetchWindowUsage(widget.merged);
    if (!mounted) return;
    setState(() {
      _windowUsage = data;
      _loadingUsage = false;
    });
  }

  String _formatBucketUsageLine(
    QuotaBucket bucket,
    QuotaWindowBucketUsage? usage,
  ) {
    final parts = <String>[];
    if (bucket.limitValue != null && bucket.usedValue != null) {
      final unit = bucket.unit.trim().isNotEmpty ? ' ${bucket.unit.trim()}' : '';
      parts.add(
        '额度 ${bucket.usedValue!.toStringAsFixed(1)} / ${bucket.limitValue!.toStringAsFixed(1)}$unit',
      );
    }
    if (_loadingUsage) {
      parts.add('统计本周期用量…');
      return parts.join(' · ');
    }
    if (usage != null && usage.supported) {
      if (bucket.idle) {
        parts.add('当前周期尚未开始');
      } else if (usage.eventCount > 0 || usage.realUsage > 0) {
        final tok = formatTokens(usage.realUsage, empty: '0');
        final costText = usage.estimatedCostUsd != null
            ? '约 ${formatUsd(usage.estimatedCostUsd, priced: usage.priced)}'
            : (usage.priced ? '\$0.00' : '未定价');
        final prefix = parts.isEmpty ? '本周期已用 ' : '本地 ';
        parts.add('$prefix$tok');
        parts.add(costText);
        if (usage.eventCount > 0) {
          parts.add('${usage.eventCount} 次');
        }
      } else {
        parts.add('本周期本地暂无用量记录');
      }
    }
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final merged = widget.merged;
    final snap = merged.primary;
    final machines = merged.machineNames;
    final age = _formatQuotaCapturedAge(snap.capturedAt, widget.now);
    final hasAnySupportedWindow = _windowUsage.values.any((u) => u.supported);

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              AgentIcon(
                agent: snap.agent,
                size: 18,
                framed: true,
                frameSize: 28,
                borderRadius: 8,
              ),
              const SizedBox(width: 9),
              Text(
                '${agentDisplayName(snap.agent)} 订阅额度',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: c.textPrimary,
                ),
              ),
              const Spacer(),
              if (widget.onTriggerRefresh != null)
                TextButton.icon(
                  onPressed: () => unawaited(widget.onTriggerRefresh!()),
                  icon: const Icon(Icons.refresh_rounded, size: 16),
                  label: const Text('立即刷新'),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            [
              if (merged.planTier.isNotEmpty) '套餐 ${merged.planTier}',
              if (merged.accountLabel.isNotEmpty) merged.accountLabel,
              if (snap.source.isNotEmpty) '来源 ${snap.source}',
              if (age.isNotEmpty) age,
            ].join(' · '),
            style: TextStyle(fontSize: 12, color: c.textTertiary),
          ),
          if (machines.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              '上报设备：${machines.join('、')}',
              style: TextStyle(fontSize: 12, color: c.textSecondary),
            ),
          ],
          if (snap.errorReason.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: snap.isAuthExpired ? c.confirmSoft : c.workingSoft,
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
              ),
              child: Text(
                snap.errorReason,
                style: TextStyle(
                  fontSize: 12,
                  color: snap.isAuthExpired ? c.confirm : c.working,
                ),
              ),
            ),
          ],
          const SizedBox(height: 16),
          for (var i = 0; i < snap.buckets.length; i++) ...[
            if (i > 0) const SizedBox(height: 12),
            _QuotaBucketBar(bucket: snap.buckets[i], now: widget.now),
            () {
              final usage = _windowUsage[snap.buckets[i].id];
              final line = _formatBucketUsageLine(snap.buckets[i], usage);
              if (line.isEmpty) return const SizedBox.shrink();
              final hasSpend = !_loadingUsage &&
                  usage != null &&
                  usage.supported &&
                  (usage.realUsage > 0 || usage.eventCount > 0);
              return Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  line,
                  style: qingyaMonoStyle(
                    size: 11,
                    color: hasSpend ? c.textSecondary : c.textTertiary,
                  ),
                ),
              );
            }(),
          ],
          if (!_loadingUsage && hasAnySupportedWindow) ...[
            const SizedBox(height: 14),
            Text(
              '本周期用量按已监测设备的本地日志与模型池统计，仅供参考',
              style: TextStyle(fontSize: 11, color: c.textTertiary),
            ),
          ],
        ],
      ),
    );
  }
}

/// 设备详情页的按机器订阅额度卡片：
/// - 主体仅展示该设备已登录的代理额度；
/// - 底部可展开查看本机探测诊断（已安装但未登录 / 已关闭等），方便排查。
class DeviceQuotaCard extends ConsumerStatefulWidget {
  const DeviceQuotaCard({
    super.key,
    required this.machineId,
    required this.machineOnline,
  });

  final String machineId;
  final bool machineOnline;

  @override
  ConsumerState<DeviceQuotaCard> createState() => _DeviceQuotaCardState();
}

class _DeviceQuotaCardState extends ConsumerState<DeviceQuotaCard> {
  bool _refreshing = false;
  bool _showDiag = false;
  DateTime _now = DateTime.now();
  Timer? _clock;

  @override
  void initState() {
    super.initState();
    _clock = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() => _now = DateTime.now());
    });
  }

  @override
  void dispose() {
    _clock?.cancel();
    super.dispose();
  }

  Future<void> _triggerRefresh() async {
    setState(() => _refreshing = true);
    try {
      await ref
          .read(quotaRepositoryProvider.notifier)
          .triggerRemoteRefresh(widget.machineId);
    } catch (_) {
      // 忽略异常，刷新按钮自动复位
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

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
    final quotas = quotaState
        .forMachine(widget.machineId)
        .where((q) => !hiddenSet.contains(q.agent.trim().toLowerCase()))
        .toList();
    final diags = quotaState.diagnosticsForMachine(widget.machineId);
    final unloggedInstalled =
        diags.where((d) => !d.loggedIn && (d.installed || d.disabled)).toList();

    if (quotas.isEmpty && unloggedInstalled.isEmpty) {
      return const SizedBox.shrink();
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: DashboardCard(
        title: '本机订阅额度',
        subtitle: quotas.isEmpty
            ? '当前设备暂未检测到已登录的订阅代理'
            : '已检测到 ${quotas.length} 个已登录代理',
        trailing: widget.machineOnline
            ? TextButton.icon(
                onPressed: _refreshing ? null : _triggerRefresh,
                icon: _refreshing
                    ? SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: c.primary,
                        ),
                      )
                    : const Icon(Icons.refresh_rounded, size: 15),
                label: const Text('刷新额度', style: TextStyle(fontSize: 12)),
              )
            : null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < quotas.length; i++) ...[
              if (i > 0) const SizedBox(height: 10),
              AgentQuotaTile(
                merged: MergedAgentQuota(
                  primary: quotas[i],
                  sources: [quotas[i]],
                ),
                now: _now,
                onTap: () => unawaited(
                  showQuotaDetailSheet(
                    context: context,
                    ref: ref,
                    merged: MergedAgentQuota(
                      primary: quotas[i],
                      sources: [quotas[i]],
                    ),
                    now: _now,
                  ),
                ),
              ),
            ],
            if (unloggedInstalled.isNotEmpty) ...[
              if (quotas.isNotEmpty) const SizedBox(height: 10),
              InkWell(
                borderRadius: BorderRadius.circular(QingyaRadius.xs),
                onTap: () => setState(() => _showDiag = !_showDiag),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: [
                      Icon(
                        _showDiag
                            ? Icons.expand_less_rounded
                            : Icons.expand_more_rounded,
                        size: 16,
                        color: c.textTertiary,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '${unloggedInstalled.length} 个已安装代理未登录或未启用',
                        style: TextStyle(fontSize: 12, color: c.textTertiary),
                      ),
                    ],
                  ),
                ),
              ),
              if (_showDiag) ...[
                const SizedBox(height: 6),
                for (final d in unloggedInstalled)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Row(
                      children: [
                        AgentIcon(agent: d.agent, size: 14),
                        const SizedBox(width: 7),
                        Text(
                          agentDisplayName(d.agent),
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                            color: c.textSecondary,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            d.message.isNotEmpty ? d.message : d.status,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: c.textTertiary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}
