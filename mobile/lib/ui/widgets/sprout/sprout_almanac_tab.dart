import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/material.dart';

import '../../../domain/sprout_garden.dart';
import '../../../domain/sprout_growth.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../common/sprout_art.dart';
import '../common/sprout_living_stage.dart';
import 'sprout_game_chrome.dart';
import 'sprout_theme_tokens.dart';

enum _AlmanacFilter { all, unlocked, locked, boosted }

/// 轻芽品种图鉴页签：
/// - 顶栏直达免滚动，桌面端 4-6 列一屏总览全部 12 品种
/// - 未解锁项采用品种专属深色剪影，强化收集悬念与轮廓辨识度
/// - 点击任意卡片从右侧滑出毛玻璃标本档案抽屉（支持试搭已解锁花器与查看历次收获日）
class SproutAlmanacTab extends StatefulWidget {
  const SproutAlmanacTab({
    super.key,
    required this.garden,
    required this.skyPhase,
    required this.onInspectDay,
    required this.onAddVarietyDayToShelf,
  });

  final SproutGardenSnapshot garden;
  final GreenhouseSkyPhase skyPhase;
  final ValueChanged<SproutDaySpecimen> onInspectDay;
  final Future<void> Function(SproutDaySpecimen specimen, SproutVariety variety)?
      onAddVarietyDayToShelf;

  @override
  State<SproutAlmanacTab> createState() => _SproutAlmanacTabState();
}

class _SproutAlmanacTabState extends State<SproutAlmanacTab> {
  _AlmanacFilter _filter = _AlmanacFilter.all;
  SproutTheme? _themeFilter;
  SproutRarity? _rarityFilter;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final garden = widget.garden;
    final boostedSet = {
      ...garden.todayForecast.qualifyingVarieties,
      for (final t in garden.todayForecast.traits)
        if (t.qualified) t.variety,
    };
    final themeItems = [
      for (final item in garden.almanac)
        if (_themeFilter == null || item.variety.theme == _themeFilter) item,
    ];
    final legendaryPoolCount = themeItems
        .where((a) => a.variety.isLegendary)
        .length;
    final legendaryUnlocked = themeItems
        .where((a) => a.unlocked && a.variety.isLegendary)
        .length;
    final total = themeItems.length;
    final unlocked = themeItems.where((a) => a.unlocked).length;

    final filtered = [
      for (final item in themeItems)
        if ((_filter == _AlmanacFilter.all ||
                (_filter == _AlmanacFilter.unlocked && item.unlocked) ||
                (_filter == _AlmanacFilter.locked && !item.unlocked) ||
                (_filter == _AlmanacFilter.boosted &&
                    boostedSet.contains(item.variety))) &&
            (_rarityFilter == null || item.variety.rarity == _rarityFilter))
          item,
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DashboardCard(
          padding: const EdgeInsets.fromLTRB(18, 14, 18, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 12,
                runSpacing: 8,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          QingyaPropArt(
                            prop: SproutPropKind.almanac,
                            size: 20,
                          ),
                          SizedBox(width: 8),
                        ],
                      ),
                      Text(
                        '品种图鉴',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                      SproutTagPill(
                        text: '已收录 $unlocked / $total',
                        color: c.done,
                        softColor: c.doneSoft,
                      ),
                      SproutTagPill(
                        text: '传说 $legendaryUnlocked / $legendaryPoolCount',
                        icon: Icons.workspace_premium_outlined,
                        color: c.working,
                        softColor: c.workingSoft,
                      ),
                    ],
                  ),
                  SizedBox(
                    width: 180,
                    child: QingyaProgressBar(
                      value: total <= 0 ? 0 : unlocked / total,
                      color: c.done,
                      height: 5,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilterPill(
                    label: '全部主题',
                    count: garden.almanac.length,
                    selected: _themeFilter == null,
                    onTap: () => setState(() => _themeFilter = null),
                  ),
                  for (final th in SproutTheme.values)
                    FilterPill(
                      label: th.labelZh,
                      count: garden.almanac
                          .where((a) => a.variety.theme == th)
                          .length,
                      selected: _themeFilter == th,
                      onTap: () => setState(
                        () => _themeFilter = _themeFilter == th ? null : th,
                      ),
                    ),
                  Container(
                    width: 1,
                    height: 16,
                    color: c.divider,
                  ),
                  FilterPill(
                    label: '全部',
                    count: total,
                    selected: _filter == _AlmanacFilter.all,
                    onTap: () => setState(() => _filter = _AlmanacFilter.all),
                  ),
                  FilterPill(
                    label: '已解锁',
                    count: unlocked,
                    selected: _filter == _AlmanacFilter.unlocked,
                    onTap: () =>
                        setState(() => _filter = _AlmanacFilter.unlocked),
                  ),
                  FilterPill(
                    label: '未解锁',
                    count: total - unlocked,
                    selected: _filter == _AlmanacFilter.locked,
                    onTap: () =>
                        setState(() => _filter = _AlmanacFilter.locked),
                  ),
                  if (boostedSet.isNotEmpty)
                    FilterPill(
                      label: '今日加成',
                      count: themeItems
                          .where((a) => boostedSet.contains(a.variety))
                          .length,
                      dotColor: c.done,
                      selected: _filter == _AlmanacFilter.boosted,
                      onTap: () =>
                          setState(() => _filter = _AlmanacFilter.boosted),
                    ),
                  Container(
                    width: 1,
                    height: 16,
                    color: c.divider,
                  ),
                  for (final r in SproutRarity.values)
                    FilterPill(
                      label: r.labelZh,
                      dotColor: SproutThemeTokens.rarityColor(c, r),
                      selected: _rarityFilter == r,
                      onTap: () => setState(
                        () => _rarityFilter = _rarityFilter == r ? null : r,
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        if (filtered.isEmpty)
          DashboardCard(
            padding: const EdgeInsets.symmetric(vertical: 36, horizontal: 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Opacity(
                  opacity: 0.72,
                  child: QingyaPropArt(
                    prop: SproutPropKind.almanac,
                    size: 46,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  '当前筛选条件下暂无匹配品种',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '切换筛选条件或继续推进今日成长解锁更多花卉。',
                  style: TextStyle(fontSize: 12.5, color: c.textSecondary),
                ),
                const SizedBox(height: 14),
                FilledButton.tonal(
                  onPressed: () => setState(() {
                    _filter = _AlmanacFilter.all;
                    _themeFilter = null;
                    _rarityFilter = null;
                  }),
                  child: const Text('查看全部品种'),
                ),
              ],
            ),
          )
        else
          LayoutBuilder(
            builder: (context, constraints) {
              final textScale = MediaQuery.textScalerOf(context)
                  .scale(1.0)
                  .clamp(1.0, 1.4);
              final cardHeight = (182 * (1.0 + (textScale - 1.0) * 0.42))
                  .roundToDouble();
              final maxExtent = constraints.maxWidth >= 1400
                  ? 235.0
                  : (constraints.maxWidth >= 820 ? 225.0 : 196.0);

              return GridView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                itemCount: filtered.length,
                gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: maxExtent,
                  mainAxisExtent: cardHeight,
                  crossAxisSpacing: 12,
                  mainAxisSpacing: 12,
                ),
                itemBuilder: (context, idx) {
                  final item = filtered[idx];
                  final boosted = boostedSet.contains(item.variety);
                  return QingyaEntrance(
                    index: idx,
                    child: _AlmanacSpecimenTile(
                      item: item,
                      boosted: boosted,
                      shortCue: item.variety.shortCueZh,
                      onTap: () => showSproutSpecimenDetail(
                        context,
                        garden: garden,
                        item: item,
                        skyPhase: widget.skyPhase,
                        onInspectDay: widget.onInspectDay,
                        onAddToShelf: widget.onAddVarietyDayToShelf,
                      ),
                    ),
                  );
                },
              );
            },
          ),
      ],
    );
  }
}

/// 精简可扫视的植物标本卡（4 个清晰锚点 + 品种剪影未解锁态）。
class _AlmanacSpecimenTile extends StatelessWidget {
  const _AlmanacSpecimenTile({
    required this.item,
    required this.boosted,
    required this.shortCue,
    required this.onTap,
  });

  final SproutVarietyProgress item;
  final bool boosted;
  final String shortCue;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final v = item.variety;
    final rarityColor = SproutThemeTokens.rarityColor(c, v.rarity);
    final unlocked = item.unlocked;

    return Semantics(
      button: true,
      label: '${v.labelZh}，${v.rarity.labelZh}，${unlocked ? '已解锁 ${item.count} 次' : '未解锁'}',
      child: DashboardCard(
        padding: const EdgeInsets.fromLTRB(12, 11, 12, 12),
        borderColor: unlocked && v.isLegendary
            ? c.working.withValues(alpha: c.isDark ? 0.36 : 0.28)
            : (boosted
                ? c.done.withValues(alpha: c.isDark ? 0.36 : 0.26)
                : null),
        expandChild: true,
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: SproutRarityBadge(rarity: v.rarity, muted: !unlocked),
                  ),
                ),
                const SizedBox(width: 4),
                if (boosted)
                  SproutTagPill(
                    text: 'UP',
                    color: c.done,
                    softColor: c.doneSoft,
                  )
                else if (unlocked)
                  Text(
                    '×${item.count}',
                    style: qingyaMonoStyle(
                      size: 11.5,
                      weight: FontWeight.w600,
                      color: c.textSecondary,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            Expanded(
              child: Center(
                child: Container(
                  width: 78,
                  height: 78,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: unlocked
                        ? rarityColor.withValues(alpha: c.isDark ? 0.12 : 0.08)
                        : c.surfaceSubtle.withValues(
                            alpha: c.isDark ? 0.60 : 0.80,
                          ),
                  ),
                  alignment: Alignment.center,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      QingyaPlantArt(
                        stage: SproutStage.bloom,
                        variety: v,
                        mood: unlocked ? SproutMood.done : SproutMood.idle,
                        size: 66,
                        silhouette: !unlocked,
                      ),
                      if (!unlocked)
                        Positioned(
                          right: 6,
                          bottom: 6,
                          child: Container(
                            width: 18,
                            height: 18,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: c.cardElevated.withValues(alpha: 0.90),
                              shape: BoxShape.circle,
                              border: Border.all(color: c.hairline, width: 0.8),
                            ),
                            child: Text(
                              '?',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                color: c.textTertiary,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              v.labelZh,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
                color: unlocked ? c.textPrimary : c.textSecondary,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              unlocked && item.firstDay.isNotEmpty
                  ? '首开 ${item.firstDay.replaceAll('-', '.')}'
                  : shortCue,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 11.5,
                color: unlocked ? c.textTertiary : c.textSecondary,
                fontFeatures: kTabularFigures,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 以温室胡桃木镶黄铜与暖羊皮纸游戏风弹窗打开品种标本精览档案（双端自适应，全安全区适配）。
void showSproutSpecimenDetail(
  BuildContext context, {
  required SproutGardenSnapshot garden,
  required SproutVarietyProgress item,
  required GreenhouseSkyPhase skyPhase,
  required ValueChanged<SproutDaySpecimen> onInspectDay,
  Future<void> Function(SproutDaySpecimen specimen, SproutVariety variety)?
      onAddToShelf,
}) {
  showDialog<void>(
    context: context,
    useRootNavigator: true,
    barrierColor: const Color(0x9A1B110A),
    builder: (ctx) {
      final size = MediaQuery.sizeOf(ctx);
      final safePad = MediaQuery.paddingOf(ctx);
      final reduced = QingyaMotion.isReduced(ctx);
      final maxW = math.min(size.width - safePad.horizontal - 24, 480.0);
      final maxH = math.min(size.height - safePad.vertical - 36, 680.0);
      return BackdropFilter(
        filter: reduced
            ? ImageFilter.blur(sigmaX: 0, sigmaY: 0)
            : ImageFilter.blur(sigmaX: 4, sigmaY: 4),
        child: Dialog(
          backgroundColor: Colors.transparent,
          elevation: 0,
          insetPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 14),
          child: Theme(
            data: sproutParchmentTheme(),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: maxW + 14,
                maxHeight: maxH + 14,
              ),
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 10, right: 10),
                    child: Container(
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(20),
                        gradient: const LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [
                            Color(0xFF5E3E26),
                            Color(0xFF3A2416),
                            Color(0xFF28180E),
                          ],
                        ),
                        border: Border.all(
                          color: SproutGameColors.brassGold,
                          width: 2.0,
                        ),
                        boxShadow: const [
                          BoxShadow(
                            color: Color(0x88150B05),
                            blurRadius: 26,
                            offset: Offset(0, 12),
                          ),
                        ],
                      ),
                      child: Container(
                        decoration: BoxDecoration(
                          color: SproutGameColors.parchment,
                          borderRadius: BorderRadius.circular(15),
                          border: Border.all(
                            color: SproutGameColors.woodFrame
                                .withValues(alpha: 0.35),
                            width: 1.0,
                          ),
                        ),
                        child: _SproutSpecimenDetailBody(
                          garden: garden,
                          item: item,
                          skyPhase: skyPhase,
                          onInspectDay: onInspectDay,
                          onAddToShelf: onAddToShelf,
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    top: 0,
                    right: 0,
                    child: SproutWaxSealCloseButton(
                      tooltip: '关闭标本档案',
                      onTap: () => Navigator.of(ctx).pop(),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}

class _SproutSpecimenDetailBody extends StatefulWidget {
  const _SproutSpecimenDetailBody({
    required this.garden,
    required this.item,
    required this.skyPhase,
    required this.onInspectDay,
    this.onAddToShelf,
  });

  final SproutGardenSnapshot garden;
  final SproutVarietyProgress item;
  final GreenhouseSkyPhase skyPhase;
  final ValueChanged<SproutDaySpecimen> onInspectDay;
  final Future<void> Function(SproutDaySpecimen specimen, SproutVariety variety)?
      onAddToShelf;

  @override
  State<_SproutSpecimenDetailBody> createState() =>
      _SproutSpecimenDetailBodyState();
}

class _SproutSpecimenDetailBodyState extends State<_SproutSpecimenDetailBody> {
  late SproutPot _previewPot;

  @override
  void initState() {
    super.initState();
    _previewPot = widget.garden.profile.equippedPot;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final v = widget.item.variety;
    final unlocked = widget.item.unlocked;
    final rarityColor = SproutThemeTokens.rarityColor(c, v.rarity);
    final unlockedPots = [
      for (final p in widget.garden.pots)
        if (p.unlocked) p.pot,
    ];
    final matchingTrait = widget.garden.todayForecast.traits
        .cast<SproutTraitProgress?>()
        .firstWhere((t) => t!.variety == v, orElse: () => null);
    final bloomDays = [
      for (final d in widget.garden.days.reversed)
        if (d.variety == v || d.draws.any((dr) => dr.variety == v)) d,
    ];

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(22, 18, 22, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 标本实景台 / 未解锁剪影台
          Center(
            child: unlocked
                ? QingyaGreenhouseWindowStage(
                    stage: SproutStage.bloom,
                    variety: v,
                    pot: _previewPot,
                    mood: SproutMood.done,
                    width: 204,
                    height: 236,
                    skyPhaseOverride: widget.skyPhase,
                    showCornerMistButton: false,
                    animatePotSwap: true,
                  )
                : Container(
                    width: 176,
                    height: 204,
                    decoration: BoxDecoration(
                      color: c.surfaceSubtle,
                      borderRadius: const BorderRadius.vertical(
                        top: Radius.circular(88),
                        bottom: Radius.circular(14),
                      ),
                      border: Border.all(color: c.hairline),
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        QingyaPlantArt(
                          stage: SproutStage.bloom,
                          variety: v,
                          size: 108,
                          silhouette: true,
                        ),
                        const SizedBox(height: 8),
                        Text(
                          '尚未邂逅此品种',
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
          const SizedBox(height: 16),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                v.labelZh,
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                  color: c.textPrimary,
                ),
              ),
              SproutRarityBadge(rarity: v.rarity, muted: !unlocked),
              SproutTagPill(
                text: v.theme.labelZh,
                color: c.textSecondary,
                softColor: c.surfaceSubtle,
              ),
              if (unlocked)
                SproutTagPill(
                  text: '收获 ${widget.item.count} 株',
                  color: rarityColor,
                  softColor: rarityColor.withValues(alpha: 0.13),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.60 : 0.78),
              borderRadius: BorderRadius.circular(QingyaRadius.md),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  unlocked ? v.poemZh : '待解锁后展开完整花语。',
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.55,
                    color: unlocked ? c.textPrimary : c.textSecondary,
                  ),
                ),
                const SizedBox(height: 8),
                const QingyaDashedDivider(),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Icon(
                      Icons.spa_outlined,
                      size: 14,
                      color: c.textSecondary,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        v.conditionZh,
                        style: TextStyle(
                          fontSize: 12,
                          color: c.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (matchingTrait != null) ...[
            const SizedBox(height: 14),
            DashboardCard(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        '今日花缘进度 · ${matchingTrait.labelZh}',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                      const Spacer(),
                      Text(
                        matchingTrait.qualified
                            ? '已激活 UP'
                            : matchingTrait.currentText,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: matchingTrait.qualified ? c.done : c.primary,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  QingyaProgressBar(
                    value: matchingTrait.ratio,
                    color: matchingTrait.qualified ? c.done : c.primary,
                    height: 5,
                  ),
                ],
              ),
            ),
          ],
          if (unlocked && unlockedPots.length > 1) ...[
            const SizedBox(height: 16),
            Text(
              '试搭已解锁花器',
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
                for (final p in unlockedPots)
                  FilterPill(
                    label: p.labelZh,
                    selected: _previewPot == p,
                    onTap: () => setState(() => _previewPot = p),
                  ),
              ],
            ),
          ],
          if (unlocked && bloomDays.isNotEmpty) ...[
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  '历次收获足迹',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: c.textSecondary,
                  ),
                ),
                const Spacer(),
                if (widget.item.firstDay.isNotEmpty)
                  Text(
                    '首开 ${widget.item.firstDay}',
                    style: qingyaMonoStyle(size: 11, color: c.textTertiary),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final daySpec in bloomDays.take(10))
                  ActionChip(
                    avatar: Icon(
                      Icons.calendar_today_rounded,
                      size: 13,
                      color: c.textSecondary,
                    ),
                    label: Text(
                      '${daySpec.day} · ${daySpec.score} 分',
                      style: qingyaMonoStyle(size: 11.5, color: c.textPrimary),
                    ),
                    onPressed: () {
                      Navigator.of(context).pop();
                      widget.onInspectDay(daySpec);
                    },
                  ),
              ],
            ),
            if (widget.onAddToShelf != null) ...[
              const SizedBox(height: 14),
              OutlinedButton.icon(
                onPressed: () async {
                  final targetDay = bloomDays.first;
                  await widget.onAddToShelf!(targetDay, v);
                },
                icon: const Icon(Icons.yard_outlined, size: 15),
                label: const Text('摆上精选展示架'),
              ),
            ],
          ],
        ],
      ),
    );
  }
}
