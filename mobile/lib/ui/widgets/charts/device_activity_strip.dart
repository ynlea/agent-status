import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../empty_state.dart';
import '../status_dot.dart';

/// 12 格设备活跃细条带（借鉴 oh-my-cpa ProviderActivityStrip）：
/// 每格代表近 12 小时内的 1 小时，空闲为淡灰轨道，有量按平方根强度着色。
class DeviceMiniActivityBar extends StatelessWidget {
  const DeviceMiniActivityBar({
    super.key,
    required this.hourlyValues,
    this.online = true,
    this.hasConfirm = false,
    this.height = 14,
  });

  final List<int> hourlyValues;
  final bool online;
  final bool hasConfirm;
  final double height;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final buckets = hourlyValues.length == 12
        ? hourlyValues
        : List<int>.generate(
            12,
            (i) => i < hourlyValues.length ? hourlyValues[i] : 0,
          );
    final peak = buckets.fold<int>(0, math.max);
    final now = DateTime.now();
    final endHour = DateTime(now.year, now.month, now.day, now.hour);
    final activeBase = hasConfirm ? c.confirm : (online ? c.done : c.primary);

    return SizedBox(
      height: height,
      child: Row(
        children: [
          for (var i = 0; i < buckets.length; i++) ...[
            if (i > 0) const SizedBox(width: 2),
            Expanded(
              child: Builder(
                builder: (_) {
                  final v = buckets[i];
                  final hourDt =
                      endHour.subtract(Duration(hours: buckets.length - 1 - i));
                  final hourLabel =
                      '${hourDt.hour.toString().padLeft(2, '0')}:00';
                  final Color fill;
                  if (v <= 0 || peak <= 0) {
                    fill = c.isDark
                        ? c.surfaceSubtle
                        : c.divider.withValues(alpha: 0.9);
                  } else {
                    final norm = math.sqrt((v / peak).clamp(0.0, 1.0));
                    fill = Color.lerp(
                      c.surfaceSubtle,
                      activeBase,
                      0.32 + 0.68 * norm,
                    )!;
                  }
                  return Tooltip(
                    message: v > 0
                        ? '$hourLabel · ${formatTokens(v, empty: '0')}'
                        : '$hourLabel · 空闲',
                    waitDuration: const Duration(milliseconds: 100),
                    child: Container(
                      height: height,
                      decoration: BoxDecoration(
                        color: fill,
                        borderRadius: BorderRadius.circular(2.5),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 首页与设备概览用的设备活跃健康条带卡（支持固定等高展开）。
class DeviceActivityStripCard extends StatelessWidget {
  const DeviceActivityStripCard({
    super.key,
    required this.machines,
    required this.sessions,
    required this.todayByMachine,
    required this.hourlyByMachine,
    this.expandChild = false,
    this.onTapMachine,
    this.onViewAll,
  });

  final List<Machine> machines;
  final List<Session> sessions;
  final Map<String, UsageMetrics> todayByMachine;
  final Map<String, List<int>> hourlyByMachine;
  final bool expandChild;
  final void Function(Machine machine)? onTapMachine;
  final VoidCallback? onViewAll;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final sorted = [...machines]
      ..sort((a, b) {
        if (a.online != b.online) return a.online ? -1 : 1;
        final au = (todayByMachine[a.machineName] ??
                todayByMachine[a.machineId])
            ?.realUsage ??
            0;
        final bu = (todayByMachine[b.machineName] ??
                todayByMachine[b.machineId])
            ?.realUsage ??
            0;
        return bu.compareTo(au);
      });

    final onlineCount = sorted.where((m) => m.online).length;

    Widget content;
    if (sorted.isEmpty) {
      content = const Center(
        child: EmptyState(
          compact: true,
          icon: Icons.dns_outlined,
          title: '暂无已接入设备',
        ),
      );
    } else {
      final rows = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < sorted.length; i++) ...[
            if (i > 0) Divider(height: 1, color: c.divider),
            _DeviceStripRow(
              machine: sorted[i],
              activeSessions: sessions
                  .where(
                    (s) =>
                        s.machineId == sorted[i].machineId && s.state.isActive,
                  )
                  .toList(),
              todayMetrics: todayByMachine[sorted[i].machineName] ??
                  todayByMachine[sorted[i].machineId],
              hourly12: hourlyByMachine[sorted[i].machineId] ?? const [],
              onTap: onTapMachine == null
                  ? null
                  : () => onTapMachine!(sorted[i]),
            ),
          ],
        ],
      );
      content = expandChild
          ? SingleChildScrollView(
              physics: const BouncingScrollPhysics(),
              child: rows,
            )
          : rows;
    }

    return DashboardCard(
      title: '设备活跃',
      expandChild: expandChild,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (sorted.isNotEmpty)
            Text(
              '$onlineCount / ${sorted.length} 在线',
              style: TextStyle(
                fontSize: 12,
                color: c.textTertiary,
                fontFeatures: kTabularFigures,
              ),
            ),
          if (onViewAll != null) ...[
            const SizedBox(width: 6),
            TextButton(
              onPressed: onViewAll,
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: const Text('全部 ›', style: TextStyle(fontSize: 12)),
            ),
          ],
        ],
      ),
      child: content,
    );
  }
}

class _DeviceStripRow extends StatelessWidget {
  const _DeviceStripRow({
    required this.machine,
    required this.activeSessions,
    required this.todayMetrics,
    required this.hourly12,
    this.onTap,
  });

  final Machine machine;
  final List<Session> activeSessions;
  final UsageMetrics? todayMetrics;
  final List<int> hourly12;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final confirmCount =
        activeSessions.where((s) => s.state == SessionState.confirm).length;
    final usage = todayMetrics?.realUsage ?? 0;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        hoverColor: c.surfaceSubtle.withValues(alpha: 0.65),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final narrow = constraints.maxWidth < 360;
              final headerRow = Row(
                children: [
                  OnlineDot(online: machine.online, size: 7.5),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Text(
                      machine.machineName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: machine.online ? c.textPrimary : c.textSecondary,
                      ),
                    ),
                  ),
                  if (confirmCount > 0) ...[
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: c.confirmSoft,
                        borderRadius: BorderRadius.circular(QingyaRadius.xs),
                      ),
                      child: Text(
                        '$confirmCount 待确认',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: c.confirm,
                        ),
                      ),
                    ),
                  ] else if (activeSessions.isNotEmpty) ...[
                    const SizedBox(width: 6),
                    Text(
                      '${activeSessions.length} 活跃',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: c.working,
                        fontWeight: FontWeight.w500,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ],
                  const SizedBox(width: 10),
                  SizedBox(
                    width: 58,
                    child: Text(
                      usage > 0 ? formatTokens(usage, empty: '0') : '—',
                      textAlign: TextAlign.right,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: usage > 0 ? c.textPrimary : c.textTertiary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ),
                  if (!narrow) ...[
                    const SizedBox(width: 14),
                    SizedBox(
                      width: 112,
                      child: DeviceMiniActivityBar(
                        hourlyValues: hourly12,
                        online: machine.online,
                        hasConfirm: confirmCount > 0,
                        height: 13,
                      ),
                    ),
                  ],
                ],
              );

              if (!narrow) return headerRow;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  headerRow,
                  const SizedBox(height: 8),
                  DeviceMiniActivityBar(
                    hourlyValues: hourly12,
                    online: machine.online,
                    hasConfirm: confirmCount > 0,
                    height: 12,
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
