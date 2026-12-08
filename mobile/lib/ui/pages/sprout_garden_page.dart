import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/repo/sprout_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../data/repo/usage_repository.dart';
import '../../domain/formatters.dart';
import '../../domain/sprout_garden.dart';
import '../../domain/sprout_growth.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/sprout_art.dart';

/// 轻芽温室：长期花圃日历、8 种品种图鉴、8 枚里程碑徽章、4 款花器换装与双端同步手记。
class SproutGardenPage extends ConsumerStatefulWidget {
  const SproutGardenPage({super.key, this.managedByShell = false});

  final bool managedByShell;

  @override
  ConsumerState<SproutGardenPage> createState() => _SproutGardenPageState();
}

class _SproutGardenPageState extends ConsumerState<SproutGardenPage> {
  int _collectionTab = 0; // 0: 品种图鉴, 1: 里程碑徽章, 2: 花器装扮
  int _tapCount = 0;
  DateTime? _selectedMonth;

  List<DateTime> _monthsFrom(List<SproutDaySpecimen> days) {
    final seen = <String, DateTime>{};
    for (final d in days) {
      final parsed = DateTime.tryParse(d.day);
      if (parsed == null) continue;
      final key = '${parsed.year}-${parsed.month}';
      seen.putIfAbsent(key, () => DateTime(parsed.year, parsed.month, 1));
    }
    final list = seen.values.toList()..sort((a, b) => a.compareTo(b));
    if (list.isEmpty) {
      final now = DateTime.now();
      return [DateTime(now.year, now.month, 1)];
    }
    return list;
  }

  Future<void> _refresh() async {
    await ref.read(sproutGardenProvider.notifier).refresh(silent: false);
  }

  void _showSnack(String message, {bool isError = false}) {
    if (!mounted) return;
    final c = context.qingya;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: isError ? c.confirm : null,
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<void> _handleEquipPot(SproutPot pot) async {
    try {
      await ref.read(sproutGardenProvider.notifier).equipPot(pot);
      _showSnack('已换上「${pot.labelZh}」，双端已同步');
    } catch (e) {
      _showSnack('切换花盆失败：$e', isError: true);
    }
  }

  Future<void> _handleFeatureBadge(SproutBadgeKind? badge) async {
    try {
      await ref.read(sproutGardenProvider.notifier).setFeaturedBadge(badge);
      _showSnack(
        badge == null
            ? '已取消展示徽章'
            : '已将「${badge.labelZh}」设为展示角标',
      );
    } catch (e) {
      _showSnack('更新展示徽章失败：$e', isError: true);
    }
  }

  Future<void> _handleHarvestToday(String day) async {
    try {
      await ref.read(sproutGardenProvider.notifier).harvestDay(day);
      _showSnack('今日高光标本已正式采撷入册');
    } catch (e) {
      _showSnack('采撷失败：$e', isError: true);
    }
  }

  void _openDayDetail(SproutDaySpecimen specimen, SproutPot pot) {
    unawaited(
      showQingyaAdaptiveSheet<void>(
        context: context,
        desktopMaxWidth: 460,
        builder: (ctx) => _DaySpecimenDetailSheet(
          specimen: specimen,
          pot: pot,
          onSaveNote: (text) async {
            await ref
                .read(sproutGardenProvider.notifier)
                .saveDayNote(specimen.day, text);
            _showSnack('手记已保存并同步');
          },
          onHarvest: specimen.isBloom && !specimen.isHarvested
              ? () => _handleHarvestToday(specimen.day)
              : null,
        ),
      ),
    );
  }

  void _openShareCard(SproutGardenSnapshot garden, SproutGrowthState live) {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => _SproutShareCardDialog(
          garden: garden,
          liveGrowth: live,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final wide = isWideLayout(context);
    final gardenAsync = ref.watch(sproutGardenProvider);
    final status = ref.watch(statusRepositoryProvider);
    final todayMetrics =
        ref.watch(todayOverviewUsageProvider).valueOrNull?.summary.metrics;

    final liveConfirm = status.activeSessions
        .where((s) => s.state.name == 'confirm')
        .length;
    final liveWorking = status.activeSessions
        .where((s) => s.state.name == 'working')
        .length;
    final liveDone = status.activeSessions
        .where((s) => s.state.name == 'done')
        .length;

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: '轻芽温室',
            leading: !widget.managedByShell && Navigator.of(context).canPop()
                ? QingyaHeaderIconButton(
                    icon: Icons.arrow_back_ios_new_rounded,
                    tooltip: '返回',
                    onTap: () => Navigator.of(context).maybePop(),
                  )
                : null,
            actions: [
              if (gardenAsync.hasValue)
                QingyaHeaderIconButton(
                  icon: Icons.ios_share_rounded,
                  tooltip: '生成温室分享卡',
                  onTap: () {
                    final g = gardenAsync.value!;
                    final live = _mergeLiveGrowth(
                      g,
                      connected: status.connected,
                      confirmCount: liveConfirm,
                      workingCount: liveWorking,
                      doneCount: liveDone,
                      todayTokens: todayMetrics?.realUsage,
                      todayEvents: todayMetrics?.eventCount ?? 0,
                    );
                    _openShareCard(g, live);
                  },
                ),
              QingyaHeaderIconButton(
                icon: Icons.refresh_rounded,
                tooltip: '刷新温室',
                loading: gardenAsync.isLoading,
                onTap: _refresh,
              ),
            ],
          ),
          Expanded(
            child: gardenAsync.when(
              loading: () => const Center(
                child: CircularProgressIndicator(strokeWidth: 2.2),
              ),
              error: (err, _) => Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.cloud_off_rounded,
                        size: 38,
                        color: c.textTertiary,
                      ),
                      const SizedBox(height: 10),
                      Text(
                        '暂时无法读取温室记录',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '$err',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 12, color: c.textSecondary),
                      ),
                      const SizedBox(height: 14),
                      FilledButton.tonal(
                        onPressed: _refresh,
                        child: const Text('重试'),
                      ),
                    ],
                  ),
                ),
              ),
              data: (garden) {
                final live = _mergeLiveGrowth(
                  garden,
                  connected: status.connected,
                  confirmCount: liveConfirm,
                  workingCount: liveWorking,
                  doneCount: liveDone,
                  todayTokens: todayMetrics?.realUsage,
                  todayEvents: todayMetrics?.eventCount ?? 0,
                );
                final months = _monthsFrom(garden.days);
                final activeMonth = _selectedMonth != null &&
                        months.any(
                          (m) =>
                              m.year == _selectedMonth!.year &&
                              m.month == _selectedMonth!.month,
                        )
                    ? _selectedMonth!
                    : months.last;

                final content = ListView(
                  padding: EdgeInsets.fromLTRB(
                    wide ? 24 : 16,
                    16,
                    wide ? 24 : 16,
                    wide ? 28 : 96,
                  ),
                  children: [
                    _buildHeroStageCard(context, garden, live, wide),
                    const SizedBox(height: 16),
                    _buildCalendarCard(
                      context,
                      garden,
                      months,
                      activeMonth,
                      wide,
                    ),
                    const SizedBox(height: 16),
                    _buildCollectionSection(context, garden, wide),
                  ],
                );

                final body = wide
                    ? Align(
                        alignment: Alignment.topCenter,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 1180),
                          child: content,
                        ),
                      )
                    : QingyaRefreshIndicator(
                        onRefresh: _refresh,
                        child: content,
                      );
                return body;
              },
            ),
          ),
        ],
      ),
    );
  }

  SproutGrowthState _mergeLiveGrowth(
    SproutGardenSnapshot garden, {
    required bool connected,
    required int confirmCount,
    required int workingCount,
    required int doneCount,
    int? todayTokens,
    int todayEvents = 0,
  }) {
    final todaySpec = garden.todaySpecimen;
    final live = SproutGrowthState.compute(
      connected: connected,
      confirmCount: confirmCount,
      workingCount: workingCount,
      doneCount: doneCount,
      todayTokens: todayTokens ?? todaySpec?.realUsage,
      todayEvents: todayEvents > (todaySpec?.eventCount ?? 0)
          ? todayEvents
          : (todaySpec?.eventCount ?? 0),
      variety: todaySpec?.variety,
      equippedPot: garden.profile.equippedPot,
    );
    if (todaySpec != null && todaySpec.score > live.score) {
      final st = SproutStage.fromScore(todaySpec.score);
      final next = st.nextThreshold;
      final progress = next == null
          ? 1.0
          : ((todaySpec.score - st.minScore) /
                  (next - st.minScore).clamp(1, 1000000))
              .clamp(0.0, 1.0);
      return live.copyWith(
        stage: st,
        score: todaySpec.score,
        stageProgress: progress,
        variety: st == SproutStage.bloom ? todaySpec.variety : null,
      );
    }
    return live;
  }

  Widget _buildHeroStageCard(
    BuildContext context,
    SproutGardenSnapshot garden,
    SproutGrowthState live,
    bool wide,
  ) {
    final c = context.qingya;
    final summary = garden.summary;
    final todaySpec = garden.todaySpecimen;
    final whisper = sproutWhisperText(
      live,
      tapIndex: _tapCount,
      cacheHitRate: todaySpec?.cacheHitRate,
      streak: summary.currentStreak,
    );
    final nextStage = live.isMaxStage
        ? null
        : SproutStage.values[live.stage.index + 1];

    final stageVisual = QingyaTapScale(
      pressedScale: 0.92,
      onTap: () {
        qingyaHapticSelection();
        setState(() => _tapCount++);
      },
      child: Container(
        width: wide ? 142 : 118,
        height: wide ? 142 : 118,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(QingyaRadius.lg),
          gradient: RadialGradient(
            center: const Alignment(0, -0.15),
            radius: 0.9,
            colors: [
              (live.isMaxStage ? c.workingSoft : c.doneSoft)
                  .withValues(alpha: c.isDark ? 0.42 : 0.72),
              c.surfaceSubtle.withValues(alpha: c.isDark ? 0.55 : 0.75),
            ],
          ),
          border: Border.all(
            color: (live.isMaxStage ? c.working : c.done)
                .withValues(alpha: 0.28),
          ),
        ),
        child: Stack(
          alignment: Alignment.center,
          children: [
            QingyaPottedSprout(
              stage: live.stage,
              variety: live.variety,
              pot: garden.profile.equippedPot,
              mood: live.mood,
              size: wide ? 116 : 96,
              glowStrength: 0.52,
            ),
            if (garden.profile.featuredBadge != null)
              Positioned(
                top: 6,
                right: 6,
                child: Tooltip(
                  message: '展示徽章：${garden.profile.featuredBadge!.labelZh}',
                  child: QingyaMilestoneBadgeArt(
                    badge: garden.profile.featuredBadge!,
                    size: 24,
                  ),
                ),
              ),
          ],
        ),
      ),
    );

    final heroInfo = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              live.displayTitle,
              style: TextStyle(
                fontSize: wide ? 21 : 18,
                fontWeight: FontWeight.w700,
                color: c.textPrimary,
                letterSpacing: -0.3,
              ),
            ),
            _SmallTagPill(
              text: 'Lv.${summary.treeLevel} ${summary.treeTitle}',
              color: c.done,
              softColor: c.doneSoft,
            ),
            if (live.isMaxStage && live.variety != null)
              _SmallTagPill(
                text: live.variety!.rarity.labelZh,
                color: _rarityColor(c, live.variety!.rarity),
                softColor:
                    _rarityColor(c, live.variety!.rarity).withValues(alpha: 0.14),
              ),
          ],
        ),
        const SizedBox(height: 8),
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 220),
          child: Container(
            key: ValueKey(whisper),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: c.surfaceSubtle,
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              border: Border.all(color: c.hairline),
            ),
            child: Row(
              children: [
                Icon(Icons.spa_outlined, size: 14, color: c.done),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    whisper,
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.4,
                      color: c.textSecondary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Text(
              live.isMaxStage
                  ? '今日成长分 ${live.score}（已满级）'
                  : '今日成长分 ${live.score} / ${live.stage.nextThreshold}',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: c.textPrimary,
                fontFeatures: kTabularFigures,
              ),
            ),
            const Spacer(),
            Text(
              nextStage == null
                  ? '花盆：${garden.profile.equippedPot.labelZh}'
                  : '下一档：${nextStage.labelZh}',
              style: TextStyle(fontSize: 11.5, color: c.textTertiary),
            ),
          ],
        ),
        const SizedBox(height: 6),
        ClipRRect(
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
          child: LinearProgressIndicator(
            value: live.stageProgress,
            minHeight: 7,
            color: live.isMaxStage ? c.working : c.done,
            backgroundColor: c.surfaceSubtle,
          ),
        ),
        if (garden.todayForecast.hintZh.isNotEmpty) ...[
          const SizedBox(height: 8),
          Row(
            children: [
              Icon(Icons.auto_awesome_rounded, size: 14, color: c.working),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  garden.todayForecast.hintZh,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: c.textSecondary,
                    height: 1.35,
                  ),
                ),
              ),
            ],
          ),
        ],
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if (todaySpec != null && todaySpec.isBloom)
              FilledButton.tonalIcon(
                onPressed: todaySpec.isHarvested
                    ? null
                    : () => _handleHarvestToday(todaySpec.day),
                icon: const QingyaPropArt(
                  prop: SproutPropKind.harvestSeal,
                  size: 18,
                ),
                label: Text(todaySpec.isHarvested ? '今日已采撷入册' : '采撷今日标本'),
                style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 34),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  textStyle: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            if (todaySpec != null)
              OutlinedButton.icon(
                onPressed: () =>
                    _openDayDetail(todaySpec, garden.profile.equippedPot),
                icon: const Icon(Icons.edit_note_rounded, size: 15),
                label: Text(
                  todaySpec.note.isEmpty ? '写一句今日手记' : '查看今日手记',
                ),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(0, 34),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  textStyle: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
          ],
        ),
      ],
    );

    return DashboardCard(
      padding: EdgeInsets.all(wide ? 20 : 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (wide)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                stageVisual,
                const SizedBox(width: 20),
                Expanded(child: heroInfo),
              ],
            )
          else ...[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                stageVisual,
                const SizedBox(width: 14),
                Expanded(child: heroInfo),
              ],
            ),
          ],
          const SizedBox(height: 16),
          Divider(height: 1, color: c.divider),
          const SizedBox(height: 14),
          // 长期沉淀核心指标带
          Row(
            children: [
              Expanded(
                child: _StatTile(
                  label: '累计绽放',
                  value: '${summary.totalBlooms} 朵',
                ),
              ),
              Expanded(
                child: _StatTile(
                  label: '当前连胜',
                  value: '${summary.currentStreak} 天',
                  sub: '最长 ${summary.longestStreak} 天',
                ),
              ),
              Expanded(
                child: _StatTile(
                  label: '历史最高',
                  value: '${summary.bestDayScore} 分',
                  sub: summary.bestDay.isNotEmpty
                      ? summary.bestDay.substring(5)
                      : '待开启',
                ),
              ),
              Expanded(
                child: _StatTile(
                  label: '品种图鉴',
                  value:
                      '${garden.unlockedVarietyCount}/${SproutVariety.values.length}',
                  sub: '徽章 ${garden.unlockedBadgeCount}/${SproutBadgeKind.values.length}',
                ),
              ),
            ],
          ),
          if (summary.nextLevelBlooms > 0) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                Text(
                  '树龄进阶 · 距下一级还差 ${(summary.nextLevelBlooms - summary.totalBlooms).clamp(0, 999)} 朵',
                  style: TextStyle(fontSize: 11.5, color: c.textSecondary),
                ),
                const Spacer(),
                Text(
                  '${summary.totalBlooms} / ${summary.nextLevelBlooms}',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 5),
            ClipRRect(
              borderRadius: BorderRadius.circular(QingyaRadius.pill),
              child: LinearProgressIndicator(
                value: summary.treeProgress,
                minHeight: 5,
                color: c.primary,
                backgroundColor: c.surfaceSubtle,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildCalendarCard(
    BuildContext context,
    SproutGardenSnapshot garden,
    List<DateTime> months,
    DateTime activeMonth,
    bool wide,
  ) {
    final c = context.qingya;
    final monthIdx = months.indexWhere(
      (m) => m.year == activeMonth.year && m.month == activeMonth.month,
    );
    final byDay = {for (final d in garden.days) d.day: d};
    final firstWeekday = activeMonth.weekday; // 1=Mon..7=Sun
    final daysInMonth =
        DateUtils.getDaysInMonth(activeMonth.year, activeMonth.month);
    final leadingBlanks = firstWeekday - 1;
    final totalCells = ((leadingBlanks + daysInMonth + 6) ~/ 7) * 7;

    int monthBlooms = 0;
    for (var dayNum = 1; dayNum <= daysInMonth; dayNum++) {
      final key =
          '${activeMonth.year.toString().padLeft(4, '0')}-${activeMonth.month.toString().padLeft(2, '0')}-${dayNum.toString().padLeft(2, '0')}';
      if (byDay[key]?.isBloom == true) monthBlooms++;
    }

    const weekLabels = ['一', '二', '三', '四', '五', '六', '日'];

    return DashboardCard(
      padding: EdgeInsets.all(wide ? 18 : 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                '花圃日历',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  color: c.textPrimary,
                ),
              ),
              const SizedBox(width: 8),
              _SmallTagPill(
                text: '本月绽放 $monthBlooms 朵',
                color: c.done,
                softColor: c.doneSoft,
              ),
              const Spacer(),
              IconButton(
                onPressed: monthIdx > 0
                    ? () => setState(() => _selectedMonth = months[monthIdx - 1])
                    : null,
                icon: const Icon(Icons.chevron_left_rounded, size: 20),
                visualDensity: VisualDensity.compact,
                tooltip: '上个月',
              ),
              Text(
                '${activeMonth.year}年${activeMonth.month}月',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: c.textPrimary,
                  fontFeatures: kTabularFigures,
                ),
              ),
              IconButton(
                onPressed: monthIdx >= 0 && monthIdx < months.length - 1
                    ? () => setState(() => _selectedMonth = months[monthIdx + 1])
                    : null,
                icon: const Icon(Icons.chevron_right_rounded, size: 20),
                visualDensity: VisualDensity.compact,
                tooltip: '下个月',
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              for (final w in weekLabels)
                Expanded(
                  child: Center(
                    child: Text(
                      w,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: c.textTertiary,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: totalCells,
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 7,
              crossAxisSpacing: wide ? 8 : 5,
              mainAxisSpacing: wide ? 8 : 5,
              childAspectRatio: wide ? 1.25 : 0.88,
            ),
            itemBuilder: (context, idx) {
              final dayNum = idx - leadingBlanks + 1;
              if (dayNum < 1 || dayNum > daysInMonth) {
                return const SizedBox.shrink();
              }
              final key =
                  '${activeMonth.year.toString().padLeft(4, '0')}-${activeMonth.month.toString().padLeft(2, '0')}-${dayNum.toString().padLeft(2, '0')}';
              final spec = byDay[key];
              final isToday = key == garden.today;
              final hasActivity = spec != null && spec.score > 0;

              return InkWell(
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
                onTap: spec == null
                    ? null
                    : () => _openDayDetail(spec, garden.profile.equippedPot),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 3,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: spec?.isBloom == true
                        ? c.doneSoft.withValues(alpha: c.isDark ? 0.34 : 0.65)
                        : hasActivity
                            ? c.surfaceSubtle
                            : c.surfaceSubtle.withValues(alpha: 0.35),
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    border: Border.all(
                      color: isToday
                          ? c.primary
                          : spec?.isRecord == true
                              ? c.working.withValues(alpha: 0.7)
                              : c.hairline,
                      width: isToday ? 1.3 : 0.8,
                    ),
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Row(
                        children: [
                          Text(
                            '$dayNum',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight:
                                  isToday ? FontWeight.w700 : FontWeight.w500,
                              color: isToday
                                  ? c.primary
                                  : hasActivity
                                      ? c.textPrimary
                                      : c.textTertiary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                          const Spacer(),
                          if (spec?.note.isNotEmpty == true)
                            Container(
                              width: 4.5,
                              height: 4.5,
                              decoration: BoxDecoration(
                                color: c.primary,
                                shape: BoxShape.circle,
                              ),
                            ),
                        ],
                      ),
                      if (spec != null && hasActivity)
                        Expanded(
                          child: Center(
                            child: QingyaPlantArt(
                              stage: spec.stage,
                              variety: spec.variety,
                              mood: spec.isBloom
                                  ? SproutMood.done
                                  : SproutMood.idle,
                              size: wide ? 34 : 26,
                              glowStrength: spec.isBloom ? 0.45 : 0.12,
                            ),
                          ),
                        )
                      else
                        Expanded(
                          child: Center(
                            child: Container(
                              width: 5,
                              height: 5,
                              decoration: BoxDecoration(
                                color: c.divider,
                                shape: BoxShape.circle,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _buildCollectionSection(
    BuildContext context,
    SproutGardenSnapshot garden,
    bool wide,
  ) {
    final c = context.qingya;
    final tabs = [
      '品种图鉴 (${garden.unlockedVarietyCount}/${SproutVariety.values.length})',
      '里程碑徽章 (${garden.unlockedBadgeCount}/${SproutBadgeKind.values.length})',
      '花器装扮 (${garden.pots.where((p) => p.unlocked).length}/${SproutPot.values.length})',
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (var i = 0; i < tabs.length; i++) ...[
                if (i > 0) const SizedBox(width: 8),
                ChoiceChip(
                  avatar: i == 0
                      ? const QingyaPropArt(
                          prop: SproutPropKind.almanac,
                          size: 18,
                        )
                      : i == 2
                          ? const QingyaPotArt(
                              pot: SproutPot.terracotta,
                              size: 18,
                            )
                          : const QingyaMilestoneBadgeArt(
                              badge: SproutBadgeKind.firstBloom,
                              size: 18,
                            ),
                  label: Text(tabs[i]),
                  selected: _collectionTab == i,
                  onSelected: (_) => setState(() => _collectionTab = i),
                  labelStyle: TextStyle(
                    fontSize: 12.5,
                    fontWeight:
                        _collectionTab == i ? FontWeight.w700 : FontWeight.w500,
                    color: _collectionTab == i ? c.textPrimary : c.textSecondary,
                  ),
                  selectedColor: c.doneSoft,
                  backgroundColor: c.card,
                  side: BorderSide(
                    color: _collectionTab == i
                        ? c.done.withValues(alpha: 0.45)
                        : c.hairline,
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),
        if (_collectionTab == 0) _buildAlmanacGrid(context, garden, wide),
        if (_collectionTab == 1) _buildBadgesGrid(context, garden, wide),
        if (_collectionTab == 2) _buildPotsGrid(context, garden, wide),
      ],
    );
  }

  Widget _buildAlmanacGrid(
    BuildContext context,
    SproutGardenSnapshot garden,
    bool wide,
  ) {
    final c = context.qingya;
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: garden.almanac.length,
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: wide ? 4 : 2,
        crossAxisSpacing: 12,
        mainAxisSpacing: 12,
        childAspectRatio: wide ? 0.88 : 0.78,
      ),
      itemBuilder: (context, idx) {
        final item = garden.almanac[idx];
        final v = item.variety;
        final rarityColor = _rarityColor(c, v.rarity);
        return DashboardCard(
          padding: const EdgeInsets.all(12),
          expandChild: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  _SmallTagPill(
                    text: v.rarity.labelZh,
                    color: item.unlocked ? rarityColor : c.textTertiary,
                    softColor: (item.unlocked ? rarityColor : c.textTertiary)
                        .withValues(alpha: 0.14),
                  ),
                  const Spacer(),
                  if (item.unlocked)
                    Text(
                      '×${item.count}',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        color: c.textSecondary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              Center(
                child: QingyaPlantArt(
                  stage: SproutStage.bloom,
                  variety: v,
                  mood: item.unlocked ? SproutMood.done : SproutMood.offline,
                  size: 64,
                  locked: !item.unlocked,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                item.unlocked ? v.labelZh : '未解锁 · ${v.labelZh}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  color: item.unlocked ? c.textPrimary : c.textSecondary,
                ),
              ),
              const SizedBox(height: 4),
              Expanded(
                child: Text(
                  item.unlocked ? v.poemZh : v.conditionZh,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 11,
                    height: 1.38,
                    color: c.textTertiary,
                  ),
                ),
              ),
              if (item.unlocked && item.firstDay.isNotEmpty)
                Text(
                  '首次 ${item.firstDay}',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 10.5,
                    color: c.done,
                    fontFeatures: kTabularFigures,
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildBadgesGrid(
    BuildContext context,
    SproutGardenSnapshot garden,
    bool wide,
  ) {
    final c = context.qingya;
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: garden.badges.length,
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: wide ? 4 : 2,
        crossAxisSpacing: 12,
        mainAxisSpacing: 12,
        childAspectRatio: wide ? 0.92 : 0.80,
      ),
      itemBuilder: (context, idx) {
        final item = garden.badges[idx];
        final b = item.badge;
        return DashboardCard(
          padding: const EdgeInsets.all(12),
          expandChild: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: QingyaMilestoneBadgeArt(
                  badge: b,
                  size: 54,
                  unlocked: item.unlocked,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                b.labelZh,
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  color: item.unlocked ? c.textPrimary : c.textSecondary,
                ),
              ),
              const SizedBox(height: 4),
              Expanded(
                child: Text(
                  b.conditionZh,
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    height: 1.35,
                    color: c.textTertiary,
                  ),
                ),
              ),
              if (item.unlocked)
                FilledButton.tonal(
                  onPressed: () =>
                      _handleFeatureBadge(item.featured ? null : b),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 30),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    textStyle: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  child: Text(item.featured ? '展示中 · 取消' : '设为展示角标'),
                )
              else ...[
                ClipRRect(
                  borderRadius: BorderRadius.circular(QingyaRadius.pill),
                  child: LinearProgressIndicator(
                    value: item.ratio,
                    minHeight: 5,
                    color: c.done,
                    backgroundColor: c.surfaceSubtle,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '${item.progress} / ${item.target}',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 10.5,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildPotsGrid(
    BuildContext context,
    SproutGardenSnapshot garden,
    bool wide,
  ) {
    final c = context.qingya;
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: garden.pots.length,
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: wide ? 4 : 2,
        crossAxisSpacing: 12,
        mainAxisSpacing: 12,
        childAspectRatio: wide ? 0.90 : 0.78,
      ),
      itemBuilder: (context, idx) {
        final item = garden.pots[idx];
        final p = item.pot;
        return DashboardCard(
          padding: const EdgeInsets.all(12),
          expandChild: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: QingyaPotArt(
                  pot: p,
                  size: 62,
                  locked: !item.unlocked,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                p.labelZh,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  color: item.unlocked ? c.textPrimary : c.textSecondary,
                ),
              ),
              const SizedBox(height: 4),
              Expanded(
                child: Text(
                  p.descriptionZh,
                  textAlign: TextAlign.center,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    height: 1.35,
                    color: c.textTertiary,
                  ),
                ),
              ),
              if (item.equipped)
                FilledButton(
                  onPressed: null,
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 32),
                    textStyle: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  child: const Text('当前装备'),
                )
              else if (item.unlocked)
                FilledButton.tonal(
                  onPressed: () => _handleEquipPot(p),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 32),
                    textStyle: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  child: const Text('换上此盆'),
                )
              else
                Text(
                  '累计绽放 ${garden.summary.totalBlooms}/${item.requiredBlooms} 朵解锁',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 11,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Color _rarityColor(QingyaPalette c, SproutRarity rarity) => switch (rarity) {
        SproutRarity.common => c.done,
        SproutRarity.uncommon => c.primary,
        SproutRarity.rare => c.device,
        SproutRarity.legendary => c.working,
      };
}

class _DaySpecimenDetailSheet extends StatefulWidget {
  const _DaySpecimenDetailSheet({
    required this.specimen,
    required this.pot,
    required this.onSaveNote,
    this.onHarvest,
  });

  final SproutDaySpecimen specimen;
  final SproutPot pot;
  final Future<void> Function(String text) onSaveNote;
  final Future<void> Function()? onHarvest;

  @override
  State<_DaySpecimenDetailSheet> createState() =>
      _DaySpecimenDetailSheetState();
}

class _DaySpecimenDetailSheetState extends State<_DaySpecimenDetailSheet> {
  late final TextEditingController _noteCtrl;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _noteCtrl = TextEditingController(text: widget.specimen.note);
  }

  @override
  void dispose() {
    _noteCtrl.dispose();
    super.dispose();
  }

  Future<void> _submitNote() async {
    setState(() => _saving = true);
    try {
      await widget.onSaveNote(_noteCtrl.text);
      if (mounted) Navigator.of(context).pop();
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final s = widget.specimen;

    return Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        16,
        20,
        20 + MediaQuery.of(context).viewInsets.bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              QingyaPottedSprout(
                stage: s.stage,
                variety: s.variety,
                pot: widget.pot,
                mood: s.isBloom ? SproutMood.done : SproutMood.idle,
                size: 72,
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${s.day} · ${s.displayName}',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: c.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      s.variety?.poemZh ?? s.stage.descriptionZh,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.4,
                        color: c.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            decoration: BoxDecoration(
              color: c.surfaceSubtle,
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(color: c.hairline),
            ),
            child: Row(
              children: [
                Expanded(
                  child: _StatTile(label: '成长分', value: '${s.score}'),
                ),
                Expanded(
                  child: _StatTile(
                    label: '当日用量',
                    value: formatTokens(s.realUsage, empty: '0'),
                  ),
                ),
                Expanded(
                  child: _StatTile(label: '有效调用', value: '${s.eventCount} 次'),
                ),
                Expanded(
                  child: _StatTile(
                    label: '缓存命中',
                    value: s.cacheHitRate == null
                        ? '—'
                        : '${(s.cacheHitRate! * 100).round()}%',
                  ),
                ),
              ],
            ),
          ),
          if (s.topAgent.isNotEmpty ||
              s.topProject.isNotEmpty ||
              s.traits.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                if (s.topProject.isNotEmpty)
                  _SmallTagPill(
                    text: '项目：${s.topProject}',
                    color: c.textSecondary,
                    softColor: c.surfaceSubtle,
                  ),
                if (s.topAgent.isNotEmpty)
                  _SmallTagPill(
                    text: '主力：${s.topAgent}',
                    color: c.primary,
                    softColor: c.primarySoft,
                  ),
                for (final t in s.traits)
                  _SmallTagPill(
                    text: '伴生 · ${t.labelZh}',
                    color: c.done,
                    softColor: c.doneSoft,
                  ),
              ],
            ),
          ],
          const SizedBox(height: 14),
          TextField(
            controller: _noteCtrl,
            maxLength: 140,
            maxLines: 2,
            decoration: InputDecoration(
              labelText: '当日开发手记（双端同步）',
              hintText: '记一句今天做完的事或心情…',
              filled: true,
              fillColor: c.card,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(QingyaRadius.md),
                borderSide: BorderSide(color: c.hairline),
              ),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              if (widget.onHarvest != null)
                OutlinedButton.icon(
                  onPressed: _saving
                      ? null
                      : () async {
                          await widget.onHarvest!();
                          if (context.mounted) Navigator.of(context).pop();
                        },
                  icon: const QingyaPropArt(
                    prop: SproutPropKind.harvestSeal,
                    size: 18,
                  ),
                  label: const Text('采撷入册'),
                ),
              const Spacer(),
              TextButton(
                onPressed: _saving ? null : () => Navigator.of(context).pop(),
                child: const Text('关闭'),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _saving ? null : _submitNote,
                child: Text(_saving ? '保存中…' : '保存手记'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 温室高光标本分享卡弹窗（支持复制文本战报与高分辨率卡片渲染验证）。
class _SproutShareCardDialog extends StatefulWidget {
  const _SproutShareCardDialog({
    required this.garden,
    required this.liveGrowth,
  });

  final SproutGardenSnapshot garden;
  final SproutGrowthState liveGrowth;

  @override
  State<_SproutShareCardDialog> createState() => _SproutShareCardDialogState();
}

class _SproutShareCardDialogState extends State<_SproutShareCardDialog> {
  final GlobalKey _cardKey = GlobalKey();
  bool _exporting = false;
  String? _statusMsg;

  Future<void> _copySummary() async {
    final g = widget.garden;
    final live = widget.liveGrowth;
    final text = [
      '🌱 轻芽温室战报 · ${g.today}',
      '今日标本：${live.displayTitle}（${live.score} 分）',
      '温室等级：Lv.${g.summary.treeLevel} ${g.summary.treeTitle}',
      '累计绽放：${g.summary.totalBlooms} 朵 · 当前连胜 ${g.summary.currentStreak} 天',
      '图鉴进度：${g.unlockedVarietyCount}/${SproutVariety.values.length} 种 · 徽章 ${g.unlockedBadgeCount}/${SproutBadgeKind.values.length} 枚',
    ].join('\n');
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    setState(() => _statusMsg = '已复制温室战报到剪贴板');
  }

  Future<void> _renderSnapshotCheck() async {
    setState(() => _exporting = true);
    try {
      final boundary =
          _cardKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
      if (boundary != null) {
        final img = await boundary.toImage(pixelRatio: kIsWeb ? 2.0 : 3.0);
        final data = await img.toByteData(format: ui.ImageByteFormat.png);
        if (data != null && mounted) {
          setState(
            () => _statusMsg =
                '高清图卡已生成（${img.width}×${img.height}，${(data.lengthInBytes / 1024).round()} KB）',
          );
        }
      }
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final g = widget.garden;
    final live = widget.liveGrowth;
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(20),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            RepaintBoundary(
              key: _cardKey,
              child: Container(
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(20),
                  gradient: const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [Color(0xFF17211E), Color(0xFF0E1316)],
                  ),
                  border: Border.all(
                    color: const Color(0xFF4AE4A2).withValues(alpha: 0.32),
                  ),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        const Text(
                          '轻芽温室 · 标本卡',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFFA7F3D0),
                          ),
                        ),
                        const Spacer(),
                        Text(
                          g.today,
                          style: const TextStyle(
                            fontSize: 11.5,
                            color: Color(0xFF9CA3AF),
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    QingyaPottedSprout(
                      stage: live.stage,
                      variety: live.variety,
                      pot: g.profile.equippedPot,
                      mood: SproutMood.done,
                      size: 118,
                      glowStrength: 0.6,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      live.displayTitle,
                      style: const TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w700,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Lv.${g.summary.treeLevel} ${g.summary.treeTitle} · ${g.profile.equippedPot.labelZh}',
                      style: const TextStyle(
                        fontSize: 12,
                        color: Color(0xFFD1D5DB),
                      ),
                    ),
                    const SizedBox(height: 14),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.06),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: _DarkCardStat(
                              label: '累计绽放',
                              value: '${g.summary.totalBlooms}',
                            ),
                          ),
                          Expanded(
                            child: _DarkCardStat(
                              label: '连胜天数',
                              value: '${g.summary.currentStreak}天',
                            ),
                          ),
                          Expanded(
                            child: _DarkCardStat(
                              label: '图鉴',
                              value:
                                  '${g.unlockedVarietyCount}/${SproutVariety.values.length}',
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (_statusMsg != null) ...[
              const SizedBox(height: 8),
              Text(
                _statusMsg!,
                style: TextStyle(fontSize: 12, color: c.done),
              ),
            ],
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                FilledButton.tonalIcon(
                  onPressed: _copySummary,
                  icon: const Icon(Icons.copy_rounded, size: 15),
                  label: const Text('复制战报'),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed: _exporting ? null : _renderSnapshotCheck,
                  icon: const Icon(Icons.image_outlined, size: 15),
                  label: Text(_exporting ? '渲染中…' : '生成高清卡'),
                ),
                const SizedBox(width: 8),
                IconButton(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded),
                  style: IconButton.styleFrom(backgroundColor: c.card),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _DarkCardStat extends StatelessWidget {
  const _DarkCardStat({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          value,
          style: const TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w700,
            color: Colors.white,
            fontFeatures: kTabularFigures,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          style: const TextStyle(fontSize: 10.5, color: Color(0xFF9CA3AF)),
        ),
      ],
    );
  }
}

class _StatTile extends StatelessWidget {
  const _StatTile({required this.label, required this.value, this.sub});

  final String label;
  final String value;
  final String? sub;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w700,
            color: c.textPrimary,
            fontFeatures: kTabularFigures,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          style: TextStyle(fontSize: 11, color: c.textTertiary),
        ),
        if (sub != null)
          Text(
            sub!,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 10, color: c.textSecondary),
          ),
      ],
    );
  }
}

class _SmallTagPill extends StatelessWidget {
  const _SmallTagPill({
    required this.text,
    required this.color,
    required this.softColor,
  });

  final String text;
  final Color color;
  final Color softColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
      decoration: BoxDecoration(
        color: softColor,
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}
