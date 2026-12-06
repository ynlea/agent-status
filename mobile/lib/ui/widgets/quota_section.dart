import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/repo/quota_repository.dart';
import '../../domain/agent_meta.dart';
import '../../domain/models.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import 'common/dashboard_card.dart';
import 'common/glass_surface.dart';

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
    final hasAlert =
        ref.watch(quotaRepositoryProvider).lowOrExpired().isNotEmpty;
    return QingyaHeaderIconButton(
      icon: Icons.donut_large_rounded,
      tooltip: '订阅额度',
      badgeDot: hasAlert,
      badgeColor: c.confirm,
      onTap: () => navigateToQuotas(context),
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
  final primary = merged.primary;
  await showQingyaAdaptiveSheet<void>(
    context: context,
    desktopMaxWidth: 500,
    builder: (ctx) {
      return _QuotaDetailSheet(
        merged: merged,
        now: now,
        onTriggerRefresh: primary.machineOnline
            ? () async {
                Navigator.of(ctx).pop();
                await ref
                    .read(quotaRepositoryProvider.notifier)
                    .triggerRemoteRefresh(
                      primary.machineId,
                      agent: primary.agent,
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
    final mid = (widget.machineId ?? '').trim();
    final ag = (widget.agent ?? '').trim().toLowerCase();

    final filtered = quotaState.quotas.where((q) {
      if (mid.isNotEmpty && q.machineId != mid) return false;
      if (ag.isNotEmpty && q.agent != ag) return false;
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
  });

  final MergedAgentQuota merged;
  final DateTime now;
  final VoidCallback onTap;

  @override
  State<AgentQuotaTile> createState() => _AgentQuotaTileState();
}

class _AgentQuotaTileState extends State<AgentQuotaTile> {
  bool _showIdle = false;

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

    return Material(
      color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.55 : 0.7),
      borderRadius: BorderRadius.circular(QingyaRadius.sm),
      child: InkWell(
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        onTap: widget.onTap,
        child: Container(
          padding: const EdgeInsets.all(13),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
            border: Border.all(
              color: snap.isAuthExpired
                  ? c.confirm.withValues(alpha: 0.45)
                  : c.hairline,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 24,
                    height: 24,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: agentColor.withValues(alpha: c.isDark ? 0.22 : 0.14),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      agentShortCode(snap.agent),
                      style: qingyaMonoStyle(
                        size: 10,
                        weight: FontWeight.w700,
                        color: agentColor,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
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
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: c.textPrimary,
                                ),
                              ),
                            ),
                            if (snap.planTier.isNotEmpty) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 1.5,
                                ),
                                decoration: BoxDecoration(
                                  color: agentColor.withValues(alpha: 0.14),
                                  borderRadius:
                                      BorderRadius.circular(QingyaRadius.xs),
                                ),
                                child: Text(
                                  snap.planTier,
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
                        if (snap.accountLabel.isNotEmpty ||
                            machines.isNotEmpty) ...[
                          const SizedBox(height: 1),
                          Text(
                            [
                              if (snap.accountLabel.isNotEmpty)
                                snap.accountLabel,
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
                  if (badge.isNotEmpty)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: snap.isAuthExpired
                            ? c.confirmSoft
                            : c.workingSoft,
                        borderRadius: BorderRadius.circular(QingyaRadius.xs),
                      ),
                      child: Text(
                        badge,
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: snap.isAuthExpired ? c.confirm : c.working,
                        ),
                      ),
                    ),
                ],
              ),
              if (snap.errorReason.isNotEmpty && !snap.isHealthy) ...[
                const SizedBox(height: 8),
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
                const SizedBox(height: 10),
                for (var i = 0; i < shownBuckets.length; i++) ...[
                  if (i > 0) const SizedBox(height: 9),
                  _QuotaBucketBar(
                    bucket: shownBuckets[i],
                    now: widget.now,
                  ),
                ],
              ],
              if (idleBuckets.isNotEmpty) ...[
                const SizedBox(height: 8),
                GestureDetector(
                  onTap: () => setState(() => _showIdle = !_showIdle),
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
              ],
            ],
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
  });

  final QuotaBucket bucket;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final rem = bucket.effectiveRemainingPct;
    final barColor = rem != null ? _quotaBarColor(c, rem) : c.textTertiary;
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
      opacity: bucket.idle ? 0.58 : 1.0,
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
                  ),
                ),
              ],
              const SizedBox(width: 8),
              Text(
                rem != null ? '${rem.toStringAsFixed(rem % 1 == 0 ? 0 : 1)}%' : '—',
                style: qingyaMonoStyle(
                  size: 12,
                  weight: FontWeight.w700,
                  color: barColor,
                ),
              ),
            ],
          ),
          const SizedBox(height: 5),
          LayoutBuilder(
            builder: (context, constraints) {
              final w = constraints.maxWidth;
              final fillW = rem != null ? (w * (rem / 100)).clamp(0.0, w) : 0.0;
              return SizedBox(
                height: 6,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Container(
                      width: w,
                      height: 6,
                      decoration: BoxDecoration(
                        color: c.divider,
                        borderRadius: BorderRadius.circular(QingyaRadius.pill),
                      ),
                    ),
                    AnimatedContainer(
                      duration: const Duration(milliseconds: 360),
                      curve: Curves.easeOutCubic,
                      width: fillW,
                      height: 6,
                      decoration: BoxDecoration(
                        color: barColor,
                        borderRadius: BorderRadius.circular(QingyaRadius.pill),
                      ),
                    ),
                    // 匀速消耗参考刻度线：当前剩余低于该刻度线意味着消耗偏快。
                    if (expectedFrac != null &&
                        expectedFrac > 0.02 &&
                        expectedFrac < 0.98)
                      Positioned(
                        left: (w * expectedFrac - 1).clamp(0.0, w - 2),
                        top: -1,
                        child: Container(
                          width: 2,
                          height: 8,
                          decoration: BoxDecoration(
                            color: c.textPrimary.withValues(alpha: 0.72),
                            borderRadius: BorderRadius.circular(1),
                          ),
                        ),
                      ),
                  ],
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

class _QuotaDetailSheet extends StatelessWidget {
  const _QuotaDetailSheet({
    required this.merged,
    required this.now,
    this.onTriggerRefresh,
  });

  final MergedAgentQuota merged;
  final DateTime now;
  final Future<void> Function()? onTriggerRefresh;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final snap = merged.primary;
    final machines = merged.machineNames;
    final age = _formatQuotaCapturedAge(snap.capturedAt, now);

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                '${agentDisplayName(snap.agent)} 订阅额度',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: c.textPrimary,
                ),
              ),
              const Spacer(),
              if (onTriggerRefresh != null)
                TextButton.icon(
                  onPressed: () => unawaited(onTriggerRefresh!()),
                  icon: const Icon(Icons.refresh_rounded, size: 16),
                  label: const Text('立即刷新'),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            [
              if (snap.planTier.isNotEmpty) '套餐 ${snap.planTier}',
              if (snap.accountLabel.isNotEmpty) snap.accountLabel,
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
            _QuotaBucketBar(bucket: snap.buckets[i], now: now),
            if (snap.buckets[i].limitValue != null &&
                snap.buckets[i].usedValue != null) ...[
              const SizedBox(height: 3),
              Text(
                '已用 ${snap.buckets[i].usedValue!.toStringAsFixed(1)} / ${snap.buckets[i].limitValue!.toStringAsFixed(1)} ${snap.buckets[i].unit}',
                style: qingyaMonoStyle(size: 11, color: c.textTertiary),
              ),
            ],
          ],
        ],
      ),
    );
  }
}

/// 总览页顶部的克制预警条：仅在存在低额度（< 20%）或登录过期代理时浮现。
class LowQuotaAlertBanner extends ConsumerWidget {
  const LowQuotaAlertBanner({super.key, this.thresholdPct = 20.0});

  final double thresholdPct;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final quotaState = ref.watch(quotaRepositoryProvider);
    final alerts = quotaState.lowOrExpired(thresholdPct: thresholdPct);
    if (alerts.isEmpty) {
      return const SizedBox.shrink();
    }
    final c = context.qingya;
    final first = alerts.first;
    final isExpired = first.isAuthExpired;
    final accent = isExpired ? c.confirm : c.working;
    final soft = isExpired ? c.confirmSoft : c.workingSoft;
    final lowPct = first.lowestRemainingPct;
    final summary = isExpired
        ? '${agentDisplayName(first.agent)} 登录已过期，建议重新登录后刷新额度'
        : '${agentDisplayName(first.agent)} 剩余额度偏低（${lowPct?.toStringAsFixed(0) ?? '0'}%）${alerts.length > 1 ? ' 等 ${alerts.length} 项' : ''}';

    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Material(
        color: soft,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        child: InkWell(
          borderRadius: BorderRadius.circular(QingyaRadius.md),
          onTap: () => navigateToQuotas(context),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(color: accent.withValues(alpha: 0.25)),
            ),
            child: Row(
              children: [
                Icon(
                  isExpired
                      ? Icons.key_off_rounded
                      : Icons.speed_rounded,
                  size: 17,
                  color: accent,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    summary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: accent,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Icon(Icons.chevron_right_rounded, size: 18, color: accent),
              ],
            ),
          ),
        ),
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
    final quotas = quotaState.forMachine(widget.machineId);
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
