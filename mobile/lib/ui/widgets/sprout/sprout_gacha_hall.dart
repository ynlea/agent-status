import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../domain/sprout_garden.dart';
import '../../../domain/sprout_growth.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../common/glass_surface.dart';
import '../common/sprout_art.dart';
import 'sprout_game_chrome.dart';

/// 轻芽祈愿花亭 V6（零卡顿动态海报 + 风格化图鉴花单 + 极简文案）：
/// - 预缓存并常驻三张 16:9 主题海报（Indexed/Layered AnimatedOpacity），切池零解码卡顿
/// - 海报叠加柔缓呼吸推镜与分主题动态粒子（传统花飘瓣 / 经典极光星芒 / 百花园斜阳花尘），无需笨重视频即可鲜活呈现
/// - 彻底剔除冗长说明文案，保留清晰视觉层级
/// - 卡池花单重做为暗胡桃木鎏金典藏橱窗，花卉放大至 78px 并带稀有度箔边与光晕
class SproutGachaHall extends StatefulWidget {
  const SproutGachaHall({
    super.key,
    required this.garden,
    required this.drawing,
    required this.onClose,
    required this.onSelectPool,
    required this.onDraw,
    required this.onOpenQuests,
    this.onInspectVariety,
  });

  final SproutGardenSnapshot garden;
  final bool drawing;
  final VoidCallback onClose;
  final Future<void> Function(SproutDrawPool pool) onSelectPool;
  final Future<void> Function(int count, SproutDrawPool pool) onDraw;
  final VoidCallback onOpenQuests;
  final ValueChanged<SproutVariety>? onInspectVariety;

  @override
  State<SproutGachaHall> createState() => _SproutGachaHallState();
}

class _SproutGachaHallState extends State<SproutGachaHall>
    with SingleTickerProviderStateMixin {
  late SproutDrawPool _selectedPool;
  late final AnimationController _livingCtrl;
  bool _showPoolRoster = false;
  bool _precached = false;

  static const List<SproutDrawPool> _orderedPools = [
    SproutDrawPool.cnTraditional,
    SproutDrawPool.classic,
    SproutDrawPool.all,
  ];

  @override
  void initState() {
    super.initState();
    _selectedPool = widget.garden.profile.drawPool;
    _livingCtrl = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 18),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_precached) {
      _precached = true;
      for (final banner in SproutGachaBanner.values) {
        precacheImage(AssetImage(banner.assetPath), context);
      }
    }
    _syncLivingMotion();
  }

  void _syncLivingMotion() {
    final reduced = QingyaMotion.isReduced(context);
    if (!reduced) {
      if (!_livingCtrl.isAnimating) {
        _livingCtrl.repeat();
      }
    } else {
      if (_livingCtrl.isAnimating) {
        _livingCtrl.stop();
      }
      _livingCtrl.value = 0;
    }
  }

  @override
  void didUpdateWidget(covariant SproutGachaHall oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.garden.profile.drawPool != widget.garden.profile.drawPool) {
      _selectedPool = widget.garden.profile.drawPool;
    }
  }

  @override
  void dispose() {
    _livingCtrl.dispose();
    super.dispose();
  }

  _PoolMeta _metaFor(SproutDrawPool pool) => switch (pool) {
        SproutDrawPool.cnTraditional => const _PoolMeta(
            title: '中国传统名花',
            badge: '雅韵专池',
            accent: Color(0xFFD96457),
            featuredVarieties: [
              SproutVariety.cnPeony,
              SproutVariety.cnPlum,
              SproutVariety.cnQionghua,
            ],
          ),
        SproutDrawPool.classic => const _PoolMeta(
            title: '轻芽经典花房',
            badge: '星辉专池',
            accent: Color(0xFF9F84F6),
            featuredVarieties: [
              SproutVariety.aurora,
              SproutVariety.golden,
              SproutVariety.wisteria,
            ],
          ),
        SproutDrawPool.all => const _PoolMeta(
            title: '百花园全收录',
            badge: '全池共赏',
            accent: Color(0xFFE0A443),
            featuredVarieties: [
              SproutVariety.golden,
              SproutVariety.cnPeony,
              SproutVariety.aurora,
            ],
          ),
      };

  Future<void> _selectPool(SproutDrawPool pool) async {
    if (_selectedPool == pool) return;
    qingyaHapticSelection();
    setState(() => _selectedPool = pool);
    await widget.onSelectPool(pool);
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final safePad = MediaQuery.paddingOf(context);
    final availW = math.max(300.0, size.width - safePad.horizontal);
    final availH = math.max(420.0, size.height - safePad.vertical);
    final compact = size.width < 760;
    final reduced = QingyaMotion.isReduced(context);
    final lottery = widget.garden.lottery;
    final freeRem = math.max(0, lottery.todayDrawsRemaining);
    final tickets = math.max(0, lottery.ticketBalance);
    final available = lottery.availableDraws;
    final claimableQuests = widget.garden.claimableQuestCount;
    final meta = _metaFor(_selectedPool);

    final poolVarieties = [
      for (final item in widget.garden.almanac)
        if (_selectedPool.containsVariety(item.variety)) item,
    ]..sort((a, b) => b.variety.rarity.index.compareTo(a.variety.rarity.index));
    final unlockedInPool = poolVarieties.where((e) => e.unlocked).length;

    final modalW = math.min(availW - (compact ? 14 : 44), 1080.0);
    final modalH = math.min(availH - (compact ? 18 : 40), 730.0);

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): widget.onClose,
      },
      child: Focus(
        autofocus: true,
        child: Stack(
          fit: StackFit.expand,
          children: [
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onClose,
              child: reduced
                  ? const ColoredBox(color: Color(0xBD17100A))
                  : BackdropFilter(
                      filter: ImageFilter.blur(sigmaX: 6, sigmaY: 6),
                      child: const ColoredBox(color: Color(0xA617100A)),
                    ),
            ),
            SafeArea(
              child: Center(
                child: SizedBox(
                  width: modalW,
                  height: modalH,
                child: Theme(
                  data: sproutParchmentTheme(),
                  child: Stack(
                    children: [
                      Positioned.fill(
                        top: 12,
                        right: 12,
                        child: Container(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(24),
                            gradient: const LinearGradient(
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                              colors: [
                                Color(0xFF3A281B),
                                Color(0xFF281B12),
                                Color(0xFF1F150E),
                              ],
                            ),
                            border: Border.all(
                              color: const Color(0xFFC9984F),
                              width: 2.2,
                            ),
                            boxShadow: const [
                              BoxShadow(
                                color: Color(0x88100905),
                                blurRadius: 36,
                                offset: Offset(0, 16),
                              ),
                            ],
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(22),
                            child: Column(
                              children: [
                                _buildTopBar(
                                  compact: compact,
                                  available: available,
                                  freeRem: freeRem,
                                  tickets: tickets,
                                  claimableQuests: claimableQuests,
                                ),
                                Expanded(
                                  child: compact
                                      ? _buildCompactBody(
                                          meta: meta,
                                          poolVarieties: poolVarieties,
                                          unlockedInPool: unlockedInPool,
                                          lottery: lottery,
                                          reduced: reduced,
                                        )
                                      : _buildWideBody(
                                          meta: meta,
                                          poolVarieties: poolVarieties,
                                          unlockedInPool: unlockedInPool,
                                          lottery: lottery,
                                          reduced: reduced,
                                        ),
                                ),
                                _buildBottomActionBar(
                                  compact: compact,
                                  available: available,
                                  freeRem: freeRem,
                                  tickets: tickets,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        top: 0,
                        right: 0,
                        child: SproutWaxSealCloseButton(
                          tooltip: '离开祈愿花亭',
                          onTap: widget.onClose,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTopBar({
    required bool compact,
    required int available,
    required int freeRem,
    required int tickets,
    required int claimableQuests,
  }) {
    final walletChip = Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: const Color(0xFF21160F),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: const Color(0xFFD6A556).withValues(alpha: 0.72),
          width: 1.1,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const QingyaPropArt(prop: SproutPropKind.wishTicket, size: 18),
          const SizedBox(width: 5),
          Text(
            '剩余 $available 抽',
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w800,
              color: Color(0xFFFDE5A6),
              fontFeatures: kTabularFigures,
            ),
          ),
          if (!compact) ...[
            const SizedBox(width: 6),
            Text(
              '免费$freeRem · 券$tickets',
              style: const TextStyle(
                fontSize: 10.5,
                color: Color(0xFFCBB28B),
                fontFeatures: kTabularFigures,
              ),
            ),
          ],
        ],
      ),
    );

    final questBtn = SproutGameButton(
      label: compact ? '领券' : '每日任务',
      prop: SproutPropKind.questScroll,
      badgeText: claimableQuests > 0 ? '+$claimableQuests' : null,
      tone: claimableQuests > 0
          ? SproutGameButtonTone.gold
          : SproutGameButtonTone.wood,
      compact: true,
      onTap: widget.onOpenQuests,
    );

    return Container(
      padding: EdgeInsets.fromLTRB(
        compact ? 12 : 20,
        compact ? 10 : 12,
        compact ? 38 : 30,
        compact ? 10 : 12,
      ),
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          colors: [Color(0xFF473121), Color(0xFF332216)],
        ),
        border: Border(
          bottom: BorderSide(color: Color(0x55D4A359), width: 1),
        ),
      ),
      child: compact
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Row(
                  children: [
                    QingyaPropArt(prop: SproutPropKind.wishTicket, size: 24),
                    SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '轻芽祈愿花亭',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.w800,
                          color: Color(0xFFFFF4DC),
                          letterSpacing: 0.4,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [walletChip, questBtn],
                ),
              ],
            )
          : Row(
              children: [
                const QingyaPropArt(prop: SproutPropKind.wishTicket, size: 26),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    '轻芽祈愿花亭',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 16.5,
                      fontWeight: FontWeight.w800,
                      color: Color(0xFFFFF4DC),
                      letterSpacing: 0.5,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                walletChip,
                const SizedBox(width: 8),
                questBtn,
              ],
            ),
    );
  }

  Widget _buildWideBody({
    required _PoolMeta meta,
    required List<SproutVarietyProgress> poolVarieties,
    required int unlockedInPool,
    required SproutLotteryStatus lottery,
    required bool reduced,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: 210,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final pool in _orderedPools) ...[
                  _PoolSelectorCard(
                    meta: _metaFor(pool),
                    banner: SproutGachaBanner.forPool(pool),
                    selected: pool == _selectedPool,
                    onTap: () => _selectPool(pool),
                  ),
                  const SizedBox(height: 10),
                ],
                const Spacer(),
                Container(
                  padding: const EdgeInsets.all(11),
                  decoration: BoxDecoration(
                    color: const Color(0xFF23170F),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: const Color(0x55D4A359),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Text(
                            '典藏保底',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: Color(0xFFF6DFAB),
                            ),
                          ),
                          const Spacer(),
                          Text(
                            '${lottery.pityCount}/${lottery.pityTarget}',
                            style: const TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w800,
                              color: Color(0xFFF6C85F),
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(99),
                        child: LinearProgressIndicator(
                          value: lottery.pityProgress,
                          minHeight: 6,
                          backgroundColor: const Color(0x33FFFFFF),
                          color: const Color(0xFFF0B84B),
                        ),
                      ),
                      const SizedBox(height: 7),
                      Row(
                        children: [
                          Text(
                            '差 ${lottery.remainingToPity} 抽出传说',
                            style: const TextStyle(
                              fontSize: 10.5,
                              color: Color(0xFFCBB28B),
                            ),
                          ),
                          const Spacer(),
                          Text(
                            '$unlockedInPool/${poolVarieties.length}',
                            style: const TextStyle(
                              fontSize: 10.5,
                              color: Color(0xFF9ED5B5),
                              fontWeight: FontWeight.w700,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: _buildPosterShowcase(
              compact: false,
              meta: meta,
              poolVarieties: poolVarieties,
              unlockedInPool: unlockedInPool,
              lottery: lottery,
              reduced: reduced,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCompactBody({
    required _PoolMeta meta,
    required List<SproutVarietyProgress> poolVarieties,
    required int unlockedInPool,
    required SproutLotteryStatus lottery,
    required bool reduced,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final pool in _orderedPools) ...[
                  _CompactPoolTab(
                    label: _metaFor(pool).title,
                    accent: _metaFor(pool).accent,
                    selected: pool == _selectedPool,
                    onTap: () => _selectPool(pool),
                  ),
                  const SizedBox(width: 8),
                ],
              ],
            ),
          ),
          const SizedBox(height: 10),
          Expanded(
            child: _buildPosterShowcase(
              compact: true,
              meta: meta,
              poolVarieties: poolVarieties,
              unlockedInPool: unlockedInPool,
              lottery: lottery,
              reduced: reduced,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPosterShowcase({
    required bool compact,
    required _PoolMeta meta,
    required List<SproutVarietyProgress> poolVarieties,
    required int unlockedInPool,
    required SproutLotteryStatus lottery,
    required bool reduced,
  }) {
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: const Color(0xFFD8A85B).withValues(alpha: 0.78),
          width: 1.8,
        ),
        boxShadow: const [
          BoxShadow(
            color: Color(0x550F0804),
            blurRadius: 18,
            offset: Offset(0, 8),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: Stack(
          fit: StackFit.expand,
          children: [
            // 三张海报常驻叠放 + 柔缓呼吸镜头推拉（切池零卡顿、自带动态生命感！）
            AnimatedBuilder(
              animation: _livingCtrl,
              builder: (context, child) {
                final angle = _livingCtrl.value * 2 * math.pi;
                final scale = reduced ? 1.0 : 1.032 + 0.020 * math.sin(angle);
                final dx = reduced ? 0.0 : math.sin(angle * 0.5) * 8.0;
                final dy = reduced ? 0.0 : math.cos(angle) * 4.5;
                return Transform.translate(
                  offset: Offset(dx, dy),
                  child: Transform.scale(scale: scale, child: child),
                );
              },
              child: Stack(
                fit: StackFit.expand,
                children: [
                  for (final pool in _orderedPools)
                    AnimatedOpacity(
                      opacity: pool == _selectedPool ? 1.0 : 0.0,
                      duration: QingyaMotion.duration(
                        context,
                        const Duration(milliseconds: 240),
                      ),
                      curve: Curves.easeOutCubic,
                      child: Image.asset(
                        SproutGachaBanner.forPool(pool).assetPath,
                        fit: BoxFit.cover,
                        alignment: Alignment.center,
                        gaplessPlayback: true,
                        filterQuality: FilterQuality.medium,
                        errorBuilder: (_, __, ___) => const ColoredBox(
                          color: Color(0xFF3A291C),
                        ),
                      ),
                    ),
                ],
              ),
            ),

            // 主题动态氛围层（花瓣飘落 / 极光星辉 / 斜阳花尘，60fps 纯轻量绘制）
            if (!reduced && !_showPoolRoster)
              Positioned.fill(
                child: IgnorePointer(
                  child: AnimatedBuilder(
                    animation: _livingCtrl,
                    builder: (context, _) => CustomPaint(
                      painter: _LivingBannerAtmospherePainter(
                        pool: _selectedPool,
                        t: _livingCtrl.value,
                      ),
                    ),
                  ),
                ),
              ),

            // 左下柔和暗角，凸显海报主体花卉与典藏标题
            Positioned.fill(
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topRight,
                      end: Alignment.bottomLeft,
                      stops: const [0.0, 0.48, 0.80, 1.0],
                      colors: [
                        Colors.transparent,
                        Colors.transparent,
                        const Color(0x781B120B),
                        const Color(0xDA160E08),
                      ],
                    ),
                  ),
                ),
              ),
            ),

            // 右上角卡池花单开关
            Positioned(
              top: 12,
              right: 12,
              child: SproutGameButton(
                label: _showPoolRoster
                    ? '返回海报'
                    : '卡池花单 $unlockedInPool/${poolVarieties.length}',
                icon: _showPoolRoster
                    ? Icons.photo_outlined
                    : Icons.auto_stories_outlined,
                tone: SproutGameButtonTone.parchment,
                compact: true,
                onTap: () => setState(() => _showPoolRoster = !_showPoolRoster),
              ),
            ),

            if (!_showPoolRoster)
              Positioned(
                left: compact ? 14 : 22,
                right: compact ? 14 : 22,
                bottom: compact ? 14 : 20,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: meta.accent,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: const Color(0xFFFFECC0),
                              width: 1,
                            ),
                          ),
                          child: Text(
                            meta.badge,
                            style: const TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w800,
                              color: Colors.white,
                              height: 1.1,
                            ),
                          ),
                        ),
                        if (compact) ...[
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xB81E140D),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: const Color(0x88E7BA6A),
                              ),
                            ),
                            child: Text(
                              '保底 ${lottery.pityCount}/${lottery.pityTarget}',
                              style: const TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                color: Color(0xFFFDE6A6),
                                fontFeatures: kTabularFigures,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      meta.title,
                      style: TextStyle(
                        fontSize: compact ? 20 : 30,
                        fontWeight: FontWeight.w800,
                        color: const Color(0xFFFFF8EA),
                        height: 1.1,
                        shadows: const [
                          Shadow(
                            color: Color(0xB8120A05),
                            blurRadius: 12,
                            offset: Offset(0, 2),
                          ),
                        ],
                      ),
                    ),
                    SizedBox(height: compact ? 8 : 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        for (final v in meta.featuredVarieties)
                          _FeaturedFlowerPill(
                            variety: v,
                            onTap: widget.onInspectVariety == null
                                ? null
                                : () => widget.onInspectVariety!(v),
                          ),
                      ],
                    ),
                  ],
                ),
              )
            else
              // 风格化暗胡桃木鎏金典藏橱窗花单（大尺寸 78px 花卉 + 稀有度箔边光晕）
              Positioned.fill(
                top: 52,
                child: Container(
                  margin: const EdgeInsets.fromLTRB(12, 4, 12, 12),
                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Color(0xF22D1F15),
                        Color(0xF51E140D),
                      ],
                    ),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: const Color(0xFFD9A95B),
                      width: 1.5,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const QingyaPropArt(
                            prop: SproutPropKind.almanac,
                            size: 20,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            '${meta.title} · 花谱',
                            style: const TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w800,
                              color: Color(0xFFFFF3D6),
                            ),
                          ),
                          const Spacer(),
                          Text(
                            '$unlockedInPool / ${poolVarieties.length}',
                            style: const TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: Color(0xFFF6D277),
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Expanded(
                        child: GridView.builder(
                          gridDelegate:
                              SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: compact ? 2 : 4,
                            mainAxisSpacing: 10,
                            crossAxisSpacing: 10,
                            childAspectRatio: compact ? 0.86 : 0.90,
                          ),
                          itemCount: poolVarieties.length,
                          itemBuilder: (context, i) => _StyledRosterPlaque(
                            item: poolVarieties[i],
                            onTap: widget.onInspectVariety == null
                                ? null
                                : () => widget.onInspectVariety!(
                                      poolVarieties[i].variety,
                                    ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildBottomActionBar({
    required bool compact,
    required int available,
    required int freeRem,
    required int tickets,
  }) {
    final canDraw1 = available >= 1 && !widget.drawing;
    final canDraw5 = available >= 5 && !widget.drawing;

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 12 : 20,
        vertical: compact ? 10 : 12,
      ),
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          colors: [Color(0xFF372518), Color(0xFF281B12)],
        ),
        border: Border(
          top: BorderSide(color: Color(0x55D4A359), width: 1),
        ),
      ),
      child: compact
          ? Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Text(
                      '免费 $freeRem · 花种券 $tickets',
                      style: const TextStyle(
                        fontSize: 11,
                        color: Color(0xFFD5BE9B),
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                    const Spacer(),
                    const Text(
                      '五连必含进阶+',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: Color(0xFFF6D277),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: SproutGameButton(
                        label: widget.drawing ? '祈愿中…' : '单抽 ×1',
                        prop: SproutPropKind.wishTicket,
                        tone: SproutGameButtonTone.parchment,
                        compact: true,
                        expand: true,
                        loading: widget.drawing,
                        onTap: canDraw1
                            ? () => widget.onDraw(1, _selectedPool)
                            : null,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: SproutGameButton(
                        label: available >= 5
                            ? '五连抽 ×5'
                            : '五连抽(差${5 - available})',
                        prop: SproutPropKind.seedJar,
                        tone: SproutGameButtonTone.gold,
                        compact: true,
                        expand: true,
                        onTap: canDraw5
                            ? () => widget.onDraw(5, _selectedPool)
                            : (available < 5 && !widget.drawing
                                ? widget.onOpenQuests
                                : null),
                      ),
                    ),
                  ],
                ),
              ],
            )
          : Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0x28F6C85F),
                    borderRadius: BorderRadius.circular(9),
                    border: Border.all(
                      color: const Color(0x66F6C85F),
                    ),
                  ),
                  child: const Text(
                    '五连抽必含进阶+',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFFFDE6A6),
                    ),
                  ),
                ),
                const Spacer(),
                SproutGameButton(
                  label: widget.drawing ? '祈愿中…' : '单抽 ×1',
                  prop: SproutPropKind.wishTicket,
                  tone: SproutGameButtonTone.parchment,
                  loading: widget.drawing,
                  onTap: canDraw1
                      ? () => widget.onDraw(1, _selectedPool)
                      : null,
                ),
                const SizedBox(width: 12),
                SproutGameButton(
                  label: available >= 5 ? '五连抽 ×5' : '五连抽（差 ${5 - available} 抽）',
                  prop: SproutPropKind.seedJar,
                  badgeText: available >= 5 ? '×5' : '领券',
                  tone: SproutGameButtonTone.gold,
                  onTap: canDraw5
                      ? () => widget.onDraw(5, _selectedPool)
                      : (!widget.drawing ? widget.onOpenQuests : null),
                ),
              ],
            ),
    );
  }
}

/// 风格化卡池花单单格典藏牌（大花图 + 稀有度箔边与微光 + 已收录火漆角标）。
class _StyledRosterPlaque extends StatefulWidget {
  const _StyledRosterPlaque({
    required this.item,
    this.onTap,
  });

  final SproutVarietyProgress item;
  final VoidCallback? onTap;

  @override
  State<_StyledRosterPlaque> createState() => _StyledRosterPlaqueState();
}

class _StyledRosterPlaqueState extends State<_StyledRosterPlaque> {
  bool _hovered = false;

  Color _rarityAccent(SproutRarity r) => switch (r) {
        SproutRarity.legendary => const Color(0xFFF4C55D),
        SproutRarity.rare => const Color(0xFFC4A0F8),
        SproutRarity.uncommon => const Color(0xFF7CD4A8),
        SproutRarity.common => const Color(0xFFD5BE9B),
      };

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final v = item.variety;
    final accent = _rarityAccent(v.rarity);

    return MouseRegion(
      cursor: widget.onTap != null ? SystemMouseCursors.click : MouseCursor.defer,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: QingyaMotion.duration(
            context,
            const Duration(milliseconds: 130),
          ),
          padding: const EdgeInsets.fromLTRB(8, 7, 8, 7),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(13),
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: item.unlocked
                  ? [
                      Color.lerp(const Color(0xFFFAF2E1), accent, 0.14)!,
                      const Color(0xFFF2E4C9),
                    ]
                  : [
                      const Color(0xFF39291E),
                      const Color(0xFF281C14),
                    ],
            ),
            border: Border.all(
              color: _hovered
                  ? accent
                  : accent.withValues(alpha: v.isLegendary ? 0.82 : 0.45),
              width: v.isLegendary || _hovered ? 1.6 : 1.05,
            ),
            boxShadow: v.isLegendary
                ? [
                    BoxShadow(
                      color: accent.withValues(alpha: 0.28),
                      blurRadius: 12,
                    ),
                  ]
                : null,
          ),
          child: Column(
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1.5,
                    ),
                    decoration: BoxDecoration(
                      color: accent.withValues(alpha: item.unlocked ? 0.22 : 0.18),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      v.rarity.labelZh,
                      style: TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w800,
                        color: item.unlocked
                            ? Color.lerp(accent, const Color(0xFF3A2410), 0.42)
                            : accent,
                      ),
                    ),
                  ),
                  const Spacer(),
                  if (item.unlocked)
                    const QingyaPropArt(
                      prop: SproutPropKind.harvestSeal,
                      size: 14,
                    )
                  else
                    Icon(
                      Icons.lock_outline_rounded,
                      size: 12,
                      color: accent.withValues(alpha: 0.65),
                    ),
                ],
              ),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, box) {
                    final artSize =
                        math.min(box.maxWidth * 0.86, box.maxHeight * 0.92).clamp(60.0, 96.0);
                    return Center(
                      child: QingyaPlantArt(
                        stage: SproutStage.bloom,
                        variety: v,
                        size: artSize,
                        silhouette: !item.unlocked,
                        silhouetteColor: const Color(0x55E2CBA6),
                      ),
                    );
                  },
                ),
              ),
              Text(
                v.labelZh,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  color: item.unlocked
                      ? SproutGameColors.inkPrimary
                      : const Color(0xFFE7D6BA),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 卡池海报动态氛围特效绘制器（按池呈现花瓣飘落 / 极光星芒 / 斜阳花尘，轻量 60fps）。
class _LivingBannerAtmospherePainter extends CustomPainter {
  const _LivingBannerAtmospherePainter({
    required this.pool,
    required this.t,
  });

  final SproutDrawPool pool;
  final double t;

  @override
  void paint(Canvas canvas, Size size) {
    final angle = t * 2 * math.pi;

    if (pool == SproutDrawPool.classic) {
      // 柔和极光绸带与闪烁星芒
      final ribbonPaint = Paint()
        ..shader = LinearGradient(
          begin: Alignment(-0.8 + 0.4 * math.sin(angle), -1.0),
          end: Alignment(0.8 - 0.3 * math.cos(angle), 0.6),
          colors: const [
            Color(0x006EE7B7),
            Color(0x2893C5FD),
            Color(0x30C4B5FD),
            Color(0x00F472B6),
          ],
        ).createShader(Rect.fromLTWH(0, 0, size.width, size.height * 0.65));
      canvas.drawRect(
        Rect.fromLTWH(0, 0, size.width, size.height * 0.65),
        ribbonPaint,
      );

      for (var i = 0; i < 18; i++) {
        final seed = i * 1.91;
        final x = size.width * ((0.06 + (i * 0.054) % 0.88)) +
            math.sin(angle + seed) * 10;
        final y = size.height * (0.08 + (i * 0.048) % 0.72) +
            math.cos(angle * 1.2 + seed) * 8;
        final twinkle = 0.25 + 0.75 * (0.5 + 0.5 * math.sin(angle * 3 + seed));
        final r = 2.4 + (i % 3) * 1.4;
        final p = Paint()
          ..color = (i.isEven
                  ? const Color(0xFFFDE68A)
                  : const Color(0xFFBAE6FD))
              .withValues(alpha: (0.85 * twinkle).clamp(0.0, 0.9));
        _drawFourPointStar(canvas, Offset(x, y), r, p);
      }
      return;
    }

    if (pool == SproutDrawPool.all) {
      // 斜射呼吸温室日光束
      final breath = 0.65 + 0.35 * math.sin(angle);
      final beamPaint = Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            const Color(0xFFFFF7D6).withValues(alpha: 0.22 * breath),
            const Color(0x00FFF7D6),
          ],
        ).createShader(Rect.fromLTWH(0, 0, size.width, size.height));
      final beam = Path()
        ..moveTo(size.width * 0.08, 0)
        ..lineTo(size.width * 0.38, 0)
        ..lineTo(size.width * 0.76, size.height)
        ..lineTo(size.width * 0.36, size.height)
        ..close();
      canvas.drawPath(beam, beamPaint);
    }

    // 传统名花 / 百花园：飘落水彩花瓣与暖金微尘
    final petalColors = pool == SproutDrawPool.cnTraditional
        ? const [
            Color(0xFFF6A8BA),
            Color(0xFFFFF2DF),
            Color(0xFFF7CE76),
          ]
        : const [
            Color(0xFFFFE5A0),
            Color(0xFFF7B8C8),
            Color(0xFFD6F3DF),
          ];

    for (var i = 0; i < 16; i++) {
      final seed = i * 1.43;
      final prog = (t + i / 16.0) % 1.0;
      final x = (size.width * (0.12 + (i * 0.061) % 0.84) +
              math.sin(prog * 4 * math.pi + seed) * 28.0) %
          size.width;
      final y = size.height * (-0.05 + prog * 1.08);
      final fade = math.sin(prog * math.pi).clamp(0.0, 1.0);
      final col = petalColors[i % petalColors.length]
          .withValues(alpha: (0.76 * fade).clamp(0.0, 0.8));
      canvas.save();
      canvas.translate(x, y);
      canvas.rotate(prog * 3 * math.pi + seed);
      canvas.drawOval(
        Rect.fromCenter(
          center: Offset.zero,
          width: 7.5 + (i % 3) * 2.2,
          height: 4.2 + (i % 2) * 1.4,
        ),
        Paint()..color = col,
      );
      canvas.restore();
    }
  }

  void _drawFourPointStar(Canvas canvas, Offset c, double r, Paint paint) {
    final path = Path()
      ..moveTo(c.dx, c.dy - r * 1.8)
      ..quadraticBezierTo(c.dx, c.dy, c.dx + r * 1.8, c.dy)
      ..quadraticBezierTo(c.dx, c.dy, c.dx, c.dy + r * 1.8)
      ..quadraticBezierTo(c.dx, c.dy, c.dx - r * 1.8, c.dy)
      ..quadraticBezierTo(c.dx, c.dy, c.dx, c.dy - r * 1.8)
      ..close();
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _LivingBannerAtmospherePainter oldDelegate) =>
      oldDelegate.pool != pool || oldDelegate.t != t;
}

class _PoolMeta {
  const _PoolMeta({
    required this.title,
    required this.badge,
    required this.accent,
    required this.featuredVarieties,
  });

  final String title;
  final String badge;
  final Color accent;
  final List<SproutVariety> featuredVarieties;
}

class _PoolSelectorCard extends StatelessWidget {
  const _PoolSelectorCard({
    required this.meta,
    required this.banner,
    required this.selected,
    required this.onTap,
  });

  final _PoolMeta meta;
  final SproutGachaBanner banner;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: QingyaMotion.duration(
            context,
            const Duration(milliseconds: 140),
          ),
          height: 82,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: selected
                  ? const Color(0xFFF6D277)
                  : const Color(0x44D4A359),
              width: selected ? 2.0 : 1.0,
            ),
            boxShadow: selected
                ? const [
                    BoxShadow(
                      color: Color(0x48F0B84B),
                      blurRadius: 12,
                      offset: Offset(0, 3),
                    ),
                  ]
                : null,
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12.5),
            child: Stack(
              fit: StackFit.expand,
              children: [
                Image.asset(
                  banner.assetPath,
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                  filterQuality: FilterQuality.low,
                  errorBuilder: (_, __, ___) => const ColoredBox(
                    color: Color(0xFF3A281B),
                  ),
                ),
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.centerLeft,
                      end: Alignment.centerRight,
                      colors: [
                        Color(selected ? 0xD41B110A : 0xCC1E140D),
                        Color(selected ? 0x661B110A : 0x991E140D),
                      ],
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: selected
                                  ? const Color(0xFFF6D277)
                                  : meta.accent.withValues(alpha: 0.7),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              meta.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w800,
                                color: selected
                                    ? const Color(0xFFFFF7E2)
                                    : const Color(0xFFE0D1B8),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        meta.badge,
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: selected
                              ? const Color(0xFFF6D277)
                              : const Color(0xFFC0A98A),
                        ),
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

class _CompactPoolTab extends StatelessWidget {
  const _CompactPoolTab({
    required this.label,
    required this.accent,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final Color accent;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: QingyaMotion.duration(
          context,
          const Duration(milliseconds: 130),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? accent : const Color(0xFF281C13),
          borderRadius: BorderRadius.circular(11),
          border: Border.all(
            color: selected
                ? const Color(0xFFFFECC0)
                : const Color(0x55D4A359),
            width: selected ? 1.4 : 1.0,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            color: selected ? Colors.white : const Color(0xFFDCC9AA),
          ),
        ),
      ),
    );
  }
}

class _FeaturedFlowerPill extends StatelessWidget {
  const _FeaturedFlowerPill({
    required this.variety,
    this.onTap,
  });

  final SproutVariety variety;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: onTap != null ? SystemMouseCursors.click : MouseCursor.defer,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.fromLTRB(5, 4, 11, 4),
          decoration: BoxDecoration(
            color: const Color(0xCC23170F),
            borderRadius: BorderRadius.circular(15),
            border: Border.all(
              color: variety.isLegendary
                  ? const Color(0xFFF2C265)
                  : const Color(0x88D4A359),
              width: 1.15,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: SproutGameColors.parchment.withValues(alpha: 0.94),
                ),
                alignment: Alignment.center,
                child: QingyaPlantArt(
                  stage: SproutStage.bloom,
                  variety: variety,
                  size: 30,
                ),
              ),
              const SizedBox(width: 7),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    variety.labelZh,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFFFFF6E3),
                      height: 1.1,
                    ),
                  ),
                  Text(
                    variety.isLegendary ? 'UP 传说' : variety.rarity.labelZh,
                    style: TextStyle(
                      fontSize: 9.5,
                      fontWeight: FontWeight.w700,
                      color: variety.isLegendary
                          ? const Color(0xFFF6D277)
                          : const Color(0xFFCBB28B),
                      height: 1.15,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
