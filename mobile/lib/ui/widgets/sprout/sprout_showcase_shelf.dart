import 'dart:async';

import 'package:flutter/material.dart';
import 'package:motor/motor.dart';

import '../../../domain/sprout_garden.dart';
import '../../../domain/sprout_growth.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../common/glass_surface.dart';
import '../common/sprout_art.dart';
import '../common/sprout_living_stage.dart';
import 'sprout_theme_tokens.dart';

/// 玻璃花房立体陈列展示架：
/// - 5 个固定均衡展示槽位（始终构图对称，空位以虚线玻璃罩引导挑选）
/// - 三层建筑搁板（景深花房窗格背墙 + 承托木台面 + 前缘木饰面 + 双侧哑光金属托架）
/// - 支持自由排序（左右调位 + 桌面拖拽换位）与每盆独立花器更换，双端持久化同步
class SproutShowcaseShelf extends StatefulWidget {
  const SproutShowcaseShelf({
    super.key,
    required this.garden,
    required this.skyPhase,
    required this.breezeTick,
    required this.onSaveSlots,
    required this.onInspectSpecimen,
  });

  final SproutGardenSnapshot garden;
  final GreenhouseSkyPhase skyPhase;
  final int breezeTick;
  final Future<void> Function(List<SproutShowcaseSlot> slots) onSaveSlots;
  final void Function(SproutDaySpecimen specimen, SproutPot pot)
      onInspectSpecimen;

  @override
  State<SproutShowcaseShelf> createState() => _SproutShowcaseShelfState();
}

class _SproutShowcaseShelfState extends State<SproutShowcaseShelf> {
  bool _manageMode = false;
  bool _saving = false;
  int _localBreezeTick = 0;

  @override
  void didUpdateWidget(covariant SproutShowcaseShelf oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.breezeTick != widget.breezeTick) {
      _localBreezeTick = widget.breezeTick;
    }
  }

  List<SproutShowcaseSlot> _currentEditableSlots() {
    final resolved = widget.garden.resolvedShowcaseEntries;
    return [for (final e in resolved) e.toSlot()];
  }

  Future<void> _commitSlots(List<SproutShowcaseSlot> next) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await widget.onSaveSlots(next);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _moveSlot(int from, int to) async {
    final list = _currentEditableSlots();
    if (from < 0 || from >= list.length || to < 0 || to >= list.length || from == to) {
      return;
    }
    qingyaHapticSelection();
    final item = list.removeAt(from);
    list.insert(to, item);
    await _commitSlots(list);
  }

  Future<void> _removeSlot(int index) async {
    final list = _currentEditableSlots();
    if (index < 0 || index >= list.length) return;
    qingyaHapticSelection();
    list.removeAt(index);
    await _commitSlots(list);
  }

  Future<void> _resetToAuto() async {
    qingyaHapticSelection();
    await _commitSlots(const []);
    if (mounted) {
      setState(() => _manageMode = false);
    }
  }

  Future<void> _openSlotEditor({int? replaceIndex}) async {
    final candidates = widget.garden.allBloomCandidates;
    if (candidates.isEmpty) return;
    final currentSlots = _currentEditableSlots();
    final existing = (replaceIndex != null && replaceIndex < currentSlots.length)
        ? currentSlots[replaceIndex]
        : null;
    final usedKeys = {
      for (var i = 0; i < currentSlots.length; i++)
        if (i != replaceIndex) currentSlots[i].identityKey,
    };

    final result = await showQingyaAdaptiveSheet<SproutShowcaseSlot>(
      context: context,
      desktopMaxWidth: 500,
      builder: (ctx) => _ShowcaseSlotEditorSheet(
        garden: widget.garden,
        candidates: candidates,
        initialSlot: existing,
        usedKeys: usedKeys,
      ),
    );
    if (result == null || !mounted) return;
    final next = List<SproutShowcaseSlot>.from(currentSlots);
    if (replaceIndex != null && replaceIndex < next.length) {
      next[replaceIndex] = result;
    } else if (next.length < kSproutMaxShowcaseSlots) {
      next.add(result);
    }
    await _commitSlots(next);
  }

  Future<void> _openPotOnlyPicker(int slotIndex) async {
    final currentSlots = _currentEditableSlots();
    if (slotIndex < 0 || slotIndex >= currentSlots.length) return;
    final target = currentSlots[slotIndex];
    final entries = widget.garden.resolvedShowcaseEntries;
    final entry = slotIndex < entries.length ? entries[slotIndex] : null;
    if (entry == null) return;

    final picked = await showQingyaAdaptiveSheet<({bool followDefault, SproutPot? pot})>(
      context: context,
      desktopMaxWidth: 440,
      builder: (ctx) => _SlotPotPickerSheet(
        garden: widget.garden,
        variety: entry.variety,
        currentCustomPot: target.pot,
      ),
    );
    if (picked == null || !mounted) return;
    final next = List<SproutShowcaseSlot>.from(currentSlots);
    next[slotIndex] = target.copyWith(
      pot: picked.pot,
      clearPot: picked.followDefault,
    );
    await _commitSlots(next);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final tokens = SproutThemeTokens.of(c);
    final entries = widget.garden.resolvedShowcaseEntries;
    final hasAnyBlooms = widget.garden.allBloomCandidates.isNotEmpty;
    final isCustomized = widget.garden.profile.showcaseSlots.isNotEmpty;

    return DashboardCard(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 10,
            runSpacing: 8,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.yard_outlined, size: 17, color: c.textSecondary),
                  const SizedBox(width: 7),
                  Text(
                    '精选花架',
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w600,
                      color: c.textPrimary,
                      letterSpacing: -0.15,
                    ),
                  ),
                  const SizedBox(width: 8),
                  SproutTagPill(
                    text: '${entries.length} / $kSproutMaxShowcaseSlots 陈列位',
                    color: entries.isNotEmpty ? c.done : c.textTertiary,
                    softColor: entries.isNotEmpty ? c.doneSoft : c.surfaceSubtle,
                  ),
                  if (isCustomized) ...[
                    const SizedBox(width: 6),
                    SproutTagPill(
                      text: '已自定义',
                      color: c.primary,
                      softColor: c.primarySoft,
                    ),
                  ],
                ],
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_manageMode && isCustomized)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: TextButton(
                        onPressed: _saving ? null : _resetToAuto,
                        style: TextButton.styleFrom(
                          minimumSize: const Size(0, 32),
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          textStyle: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        child: const Text('恢复自动'),
                      ),
                    ),
                  if (hasAnyBlooms)
                    SproutCareChipButton(
                      icon: _manageMode
                          ? Icons.check_rounded
                          : Icons.tune_rounded,
                      label: _manageMode ? '完成整理' : '管理陈列',
                      highlighted: _manageMode,
                      accent: c.primary,
                      onTap: _saving
                          ? null
                          : () {
                              qingyaHapticSelection();
                              setState(() => _manageMode = !_manageMode);
                            },
                    ),
                ],
              ),
            ],
          ),
          if (_manageMode) ...[
            const SizedBox(height: 8),
            Text(
              '拖拽或轻点左右箭头调整排序，点花盆图标可为每一盆单独搭配已解锁花器。',
              style: TextStyle(fontSize: 12, color: c.textSecondary),
            ),
          ],
          const SizedBox(height: 12),
          LayoutBuilder(
            builder: (context, constraints) {
              final availW = constraints.maxWidth;
              final fitFive = availW >= 580;
              const minMobileSlotW = 116.0;
              final rowW = fitFive
                  ? availW
                  : (kSproutMaxShowcaseSlots * minMobileSlotW + 24.0);

              Widget buildShelfStructure() {
                return Container(
                  width: fitFive ? null : rowW,
                  decoration: BoxDecoration(
                    color: tokens.alcoveBg,
                    borderRadius: BorderRadius.circular(QingyaRadius.md),
                    border: Border.all(color: tokens.alcoveBorder, width: 0.85),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: IgnorePointer(
                          child: CustomPaint(
                            painter: _BotanicalShelfBackdropPainter(
                              tokens: tokens,
                              skyPhase: widget.skyPhase,
                              isDark: c.isDark,
                            ),
                          ),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            // 5 个盆栽与空位玻璃罩
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                for (var i = 0; i < kSproutMaxShowcaseSlots; i++)
                                  Expanded(
                                    child: _buildSlotPedestal(
                                      context,
                                      tokens: tokens,
                                      index: i,
                                      entry: i < entries.length ? entries[i] : null,
                                      totalOccupied: entries.length,
                                      hasAnyBlooms: hasAnyBlooms,
                                    ),
                                  ),
                              ],
                            ),
                            // 立体三段木艺搁板 + 双侧托架
                            _ArchitecturalWoodenLedge(tokens: tokens),
                            const SizedBox(height: 8),
                            // 对应 5 块标本铭牌 / 管理操作条
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                for (var i = 0; i < kSproutMaxShowcaseSlots; i++)
                                  Expanded(
                                    child: _buildSlotPlaque(
                                      context,
                                      tokens: tokens,
                                      index: i,
                                      entry: i < entries.length ? entries[i] : null,
                                      totalOccupied: entries.length,
                                      hasAnyBlooms: hasAnyBlooms,
                                    ),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                );
              }

              if (fitFive) return buildShelfStructure();
              return ShaderMask(
                shaderCallback: (rect) => const LinearGradient(
                  begin: Alignment.centerLeft,
                  end: Alignment.centerRight,
                  stops: [0.0, 0.90, 1.0],
                  colors: [Colors.white, Colors.white, Colors.transparent],
                ).createShader(rect),
                blendMode: BlendMode.dstIn,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  physics: const BouncingScrollPhysics(),
                  child: buildShelfStructure(),
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _buildSlotPedestal(
    BuildContext context, {
    required SproutThemeTokens tokens,
    required int index,
    required SproutShowcaseEntry? entry,
    required int totalOccupied,
    required bool hasAnyBlooms,
  }) {
    if (entry == null) {
      return _EmptyShelfCloche(
        canAdd: hasAnyBlooms && index == totalOccupied,
        hasAnyBlooms: hasAnyBlooms,
        onTap: hasAnyBlooms ? () => unawaited(_openSlotEditor()) : null,
      );
    }

    final slotTile = _ShelfSpecimenTile(
      entry: entry,
      index: index,
      tokens: tokens,
      breezeTick: _localBreezeTick,
      manageMode: _manageMode,
      onTap: () {
        if (_manageMode) {
          unawaited(_openSlotEditor(replaceIndex: index));
        } else {
          widget.onInspectSpecimen(entry.specimen, entry.pot);
        }
      },
      onQuickPot: () => unawaited(_openPotOnlyPicker(index)),
    );

    if (!_manageMode || totalOccupied <= 1) {
      return slotTile;
    }

    return DragTarget<int>(
      onWillAcceptWithDetails: (details) =>
          details.data != index && details.data < totalOccupied,
      onAcceptWithDetails: (details) => unawaited(_moveSlot(details.data, index)),
      builder: (context, candidateData, _) {
        final highlight = candidateData.isNotEmpty;
        final c = context.qingya;
        return AnimatedContainer(
          duration: QingyaMotion.duration(context, QingyaMotion.micro),
          decoration: highlight
              ? BoxDecoration(
                  color: c.primarySoft.withValues(alpha: 0.55),
                  borderRadius: BorderRadius.circular(QingyaRadius.sm),
                  border: Border.all(color: c.primary, width: 1.1),
                )
              : null,
          child: Draggable<int>(
            data: index,
            feedback: Material(
              color: Colors.transparent,
              child: Opacity(
                opacity: 0.88,
                child: QingyaPottedSprout(
                  stage: SproutStage.bloom,
                  variety: entry.variety,
                  pot: entry.pot,
                  mood: SproutMood.done,
                  size: 86,
                  animate: false,
                ),
              ),
            ),
            childWhenDragging: Opacity(opacity: 0.30, child: slotTile),
            child: slotTile,
          ),
        );
      },
    );
  }

  Widget _buildSlotPlaque(
    BuildContext context, {
    required SproutThemeTokens tokens,
    required int index,
    required SproutShowcaseEntry? entry,
    required int totalOccupied,
    required bool hasAnyBlooms,
  }) {
    final c = context.qingya;
    if (entry == null) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          decoration: BoxDecoration(
            color: tokens.plaqueBg.withValues(alpha: 0.45),
            borderRadius: BorderRadius.circular(QingyaRadius.xs),
            border: Border.all(
              color: tokens.plaqueBorder.withValues(alpha: 0.55),
              width: 0.7,
            ),
          ),
          child: Text(
            hasAnyBlooms ? '空位 · 可入架' : '待绽放',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 11, color: c.textTertiary),
          ),
        ),
      );
    }

    final shortDay = entry.specimen.day.length >= 10
        ? entry.specimen.day.substring(5).replaceAll('-', '.')
        : entry.specimen.day;
    final rarityColor = SproutThemeTokens.rarityColor(c, entry.variety.rarity);

    if (_manageMode) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
          decoration: BoxDecoration(
            color: tokens.plaqueBg,
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
            border: Border.all(color: tokens.plaqueBorder, width: 0.8),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                entry.variety.labelZh,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: c.textPrimary,
                ),
              ),
              const SizedBox(height: 4),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  _MiniSlotIconBtn(
                    icon: Icons.chevron_left_rounded,
                    tooltip: '左移一位',
                    onTap: index > 0
                        ? () => unawaited(_moveSlot(index, index - 1))
                        : null,
                  ),
                  _MiniSlotIconBtn(
                    icon: Icons.palette_outlined,
                    tooltip: '更换此盆花器（${entry.pot.labelZh}）',
                    accent: entry.customPot != null ? c.primary : null,
                    onTap: () => unawaited(_openPotOnlyPicker(index)),
                  ),
                  _MiniSlotIconBtn(
                    icon: Icons.close_rounded,
                    tooltip: '移出展示架',
                    accent: c.confirm,
                    onTap: () => unawaited(_removeSlot(index)),
                  ),
                  _MiniSlotIconBtn(
                    icon: Icons.chevron_right_rounded,
                    tooltip: '右移一位',
                    onTap: index < totalOccupied - 1
                        ? () => unawaited(_moveSlot(index, index + 1))
                        : null,
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        child: InkWell(
          onTap: () => widget.onInspectSpecimen(entry.specimen, entry.pot),
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 6),
            decoration: BoxDecoration(
              color: tokens.plaqueBg,
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              border: Border.all(
                color: entry.variety.isLegendary
                    ? c.working.withValues(alpha: 0.36)
                    : tokens.plaqueBorder,
                width: 0.8,
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Container(
                      width: 5,
                      height: 5,
                      decoration: BoxDecoration(
                        color: rarityColor,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        entry.variety.labelZh,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      shortDay,
                      style: qingyaMonoStyle(
                        size: 10.5,
                        color: c.textTertiary,
                      ),
                    ),
                    if (entry.customPot != null) ...[
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          entry.pot.labelZh,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10,
                            color: c.primary,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ShelfSpecimenTile extends StatefulWidget {
  const _ShelfSpecimenTile({
    required this.entry,
    required this.index,
    required this.tokens,
    required this.breezeTick,
    required this.manageMode,
    required this.onTap,
    required this.onQuickPot,
  });

  final SproutShowcaseEntry entry;
  final int index;
  final SproutThemeTokens tokens;
  final int breezeTick;
  final bool manageMode;
  final VoidCallback onTap;
  final VoidCallback onQuickPot;

  @override
  State<_ShelfSpecimenTile> createState() => _ShelfSpecimenTileState();
}

class _ShelfSpecimenTileState extends State<_ShelfSpecimenTile> {
  bool _hovered = false;
  int _staggeredBreezeTick = 0;
  Timer? _breezeTimer;

  @override
  void didUpdateWidget(covariant _ShelfSpecimenTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.breezeTick != widget.breezeTick && widget.breezeTick > 0) {
      _breezeTimer?.cancel();
      _breezeTimer = Timer(Duration(milliseconds: widget.index * 90), () {
        if (!mounted) return;
        setState(() => _staggeredBreezeTick = widget.breezeTick);
      });
    }
  }

  @override
  void dispose() {
    _breezeTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final entry = widget.entry;
    final rarityColor = SproutThemeTokens.rarityColor(c, entry.variety.rarity);
    final reduced = QingyaMotion.isReduced(context);
    final showAura =
        entry.variety.isLegendary || entry.variety.rarity == SproutRarity.rare;

    final tip = [
      entry.specimen.day,
      entry.variety.labelZh,
      entry.pot.labelZh,
      if (entry.specimen.topProject.isNotEmpty) entry.specimen.topProject,
      '${entry.specimen.score} 分',
    ].join(' · ');

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Tooltip(
        message: widget.manageMode ? '点击更换此位标本或拖拽排序' : tip,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: SizedBox(
            height: 110,
            child: Stack(
              alignment: Alignment.bottomCenter,
              clipBehavior: Clip.none,
              children: [
                // 悬停柔光聚光锥
                Positioned.fill(
                  child: AnimatedOpacity(
                    duration: QingyaMotion.duration(context, QingyaMotion.fast),
                    opacity: _hovered ? 1.0 : 0.0,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: RadialGradient(
                          center: const Alignment(0, -0.35),
                          radius: 0.85,
                          colors: [
                            widget.tokens.spotlightColor,
                            Colors.transparent,
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                // 传说 / 稀有标本克制背光晕
                if (showAura)
                  Positioned(
                    bottom: 20,
                    child: Container(
                      width: 68,
                      height: 68,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        gradient: RadialGradient(
                          colors: [
                            rarityColor.withValues(
                              alpha: entry.variety.isLegendary
                                  ? (c.isDark ? 0.24 : 0.16)
                                  : (c.isDark ? 0.16 : 0.10),
                            ),
                            Colors.transparent,
                          ],
                        ),
                      ),
                    ),
                  ),
                // 花盆底部接触阴影
                Positioned(
                  bottom: 1,
                  child: Container(
                    width: 48,
                    height: 8,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(QingyaRadius.pill),
                      gradient: RadialGradient(
                        colors: [
                          Colors.black.withValues(alpha: c.isDark ? 0.48 : 0.22),
                          Colors.transparent,
                        ],
                      ),
                    ),
                  ),
                ),
                // 三层真栽种盆栽（悬停轻抬 4px）
                SingleMotionBuilder(
                  motion: QingyaMotion.springHover,
                  value: _hovered ? -4.0 : 0.0,
                  active: !reduced,
                  builder: (context, liftY, child) => Transform.translate(
                    offset: Offset(0, liftY),
                    child: child,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: QingyaPottedSprout(
                      stage: SproutStage.bloom,
                      variety: entry.variety,
                      pot: entry.pot,
                      mood: SproutMood.done,
                      size: 90,
                      glowStrength: entry.variety.isLegendary ? 0.50 : 0.28,
                      swayPhaseOffset: widget.index * 1.15,
                      animatePotSwap: true,
                      breezeTick: _staggeredBreezeTick,
                    ),
                  ),
                ),
                // 置顶 / 悬停快捷换盆小角标
                if (!widget.manageMode && _hovered)
                  Positioned(
                    top: 2,
                    right: 6,
                    child: Tooltip(
                      message: '单独更换此盆花器',
                      child: GestureDetector(
                        onTap: widget.onQuickPot,
                        child: Container(
                          width: 24,
                          height: 24,
                          decoration: BoxDecoration(
                            color: c.cardElevated.withValues(alpha: 0.92),
                            shape: BoxShape.circle,
                            border: Border.all(color: c.hairline, width: 0.8),
                            boxShadow: c.cardShadow,
                          ),
                          child: Icon(
                            Icons.palette_outlined,
                            size: 13,
                            color: c.primary,
                          ),
                        ),
                      ),
                    ),
                  )
                else if (entry.specimen.isPinned && !widget.manageMode)
                  Positioned(
                    top: 4,
                    right: 12,
                    child: Icon(
                      Icons.push_pin_rounded,
                      size: 12,
                      color: c.working,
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

/// 展示架空位玻璃罩占位，避免少于 5 盆时构图偏斜，并可直接点选上新标本。
class _EmptyShelfCloche extends StatelessWidget {
  const _EmptyShelfCloche({
    required this.canAdd,
    required this.hasAnyBlooms,
    this.onTap,
  });

  final bool canAdd;
  final bool hasAnyBlooms;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final body = SizedBox(
      height: 110,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.only(top: 18, bottom: 6),
          child: Container(
            width: 58,
            height: 76,
            decoration: BoxDecoration(
              color: c.card.withValues(alpha: c.isDark ? 0.22 : 0.36),
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(29),
                bottom: Radius.circular(8),
              ),
              border: Border.all(
                color: canAdd
                    ? c.primary.withValues(alpha: 0.42)
                    : c.hairline.withValues(alpha: 0.72),
                width: canAdd ? 1.1 : 0.85,
              ),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  hasAnyBlooms ? Icons.add_rounded : Icons.eco_outlined,
                  size: 18,
                  color: canAdd ? c.primary : c.textTertiary.withValues(alpha: 0.65),
                ),
                const SizedBox(height: 3),
                Text(
                  hasAnyBlooms ? '入架' : '空位',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: canAdd ? FontWeight.w600 : FontWeight.w400,
                    color: canAdd ? c.primary : c.textTertiary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    if (onTap == null) return body;
    return Tooltip(
      message: '挑选一株已开花的标本摆上展示架',
      child: QingyaTapScale(
        onTap: onTap,
        pressedScale: 0.95,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
            child: body,
          ),
        ),
      ),
    );
  }
}

/// 三段式建筑木艺搁板 + 左右极简托架。
class _ArchitecturalWoodenLedge extends StatelessWidget {
  const _ArchitecturalWoodenLedge({required this.tokens});

  final SproutThemeTokens tokens;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 26,
      child: CustomPaint(
        painter: _WoodenLedgePainter(tokens: tokens),
        size: const Size(double.infinity, 26),
      ),
    );
  }
}

class _WoodenLedgePainter extends CustomPainter {
  const _WoodenLedgePainter({required this.tokens});

  final SproutThemeTokens tokens;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    const topH = 8.0;
    const fasciaH = 10.0;

    // 1. 柔和下投阴影
    final shadowRect = Rect.fromLTWH(10, topH + fasciaH - 1, w - 20, 8);
    canvas.drawRRect(
      RRect.fromRectAndRadius(shadowRect, const Radius.circular(6)),
      Paint()
        ..color = Colors.black.withValues(alpha: 0.16)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5),
    );

    // 2. 透视顶面承托坡面
    final topPath = Path()
      ..moveTo(8, 0)
      ..lineTo(w - 8, 0)
      ..lineTo(w - 2, topH)
      ..lineTo(2, topH)
      ..close();
    canvas.drawPath(
      topPath,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [tokens.ledgeTopStart, tokens.ledgeTopEnd],
        ).createShader(Rect.fromLTWH(0, 0, w, topH)),
    );

    // 3. 前缘木饰面
    final fasciaRect = RRect.fromRectAndCorners(
      Rect.fromLTWH(2, topH, w - 4, fasciaH),
      bottomLeft: const Radius.circular(4),
      bottomRight: const Radius.circular(4),
    );
    canvas.drawRRect(
      fasciaRect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [tokens.fasciaTop, tokens.fasciaBottom],
        ).createShader(Rect.fromLTWH(2, topH, w - 4, fasciaH)),
    );
    canvas.drawRRect(
      fasciaRect,
      Paint()
        ..color = tokens.fasciaBorder
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.75,
    );

    // 顶部受光细线
    canvas.drawLine(
      const Offset(4, topH),
      Offset(w - 4, topH),
      Paint()
        ..color = Colors.white.withValues(alpha: 0.24)
        ..strokeWidth = 0.8,
    );

    // 4. 左右哑光金属角码托架
    final bracketPaint = Paint()
      ..color = tokens.bracketColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    const bx = 26.0;
    const by = topH + fasciaH;
    // 左托架
    final leftBracket = Path()
      ..moveTo(bx, by)
      ..lineTo(bx, by + 6.5)
      ..moveTo(bx, by + 5.0)
      ..lineTo(bx + 8, by);
    canvas.drawPath(leftBracket, bracketPaint);
    // 右托架
    final rightBracket = Path()
      ..moveTo(w - bx, by)
      ..lineTo(w - bx, by + 6.5)
      ..moveTo(w - bx, by + 5.0)
      ..lineTo(w - bx - 8, by);
    canvas.drawPath(rightBracket, bracketPaint);
  }

  @override
  bool shouldRepaint(covariant _WoodenLedgePainter oldDelegate) =>
      oldDelegate.tokens != tokens;
}

class _BotanicalShelfBackdropPainter extends CustomPainter {
  const _BotanicalShelfBackdropPainter({
    required this.tokens,
    required this.skyPhase,
    required this.isDark,
  });

  final SproutThemeTokens tokens;
  final GreenhouseSkyPhase skyPhase;
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    final washColor = switch (skyPhase) {
      GreenhouseSkyPhase.morning =>
        isDark ? const Color(0x16FFE7B8) : const Color(0x28FFF3D1),
      GreenhouseSkyPhase.day =>
        isDark ? const Color(0x14CCF7DC) : const Color(0x24E2F8E9),
      GreenhouseSkyPhase.dusk =>
        isDark ? const Color(0x18FBC193) : const Color(0x28FDE0C8),
      GreenhouseSkyPhase.night =>
        isDark ? const Color(0x188EC8FF) : const Color(0x20D6E9FF),
    };

    // 斜射柔光带
    final beam = Path()
      ..moveTo(w * 0.06, 0)
      ..lineTo(w * 0.44, 0)
      ..lineTo(w * 0.62, h * 0.72)
      ..lineTo(w * 0.22, h * 0.72)
      ..close();
    canvas.drawPath(
      beam,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [washColor, Colors.transparent],
        ).createShader(Rect.fromLTWH(0, 0, w, h * 0.75)),
    );

    // 极细花房竖向玻璃窗格
    final mullionPaint = Paint()
      ..color = tokens.mullionColor
      ..strokeWidth = 0.9;
    const cols = 5;
    for (var i = 1; i < cols; i++) {
      final x = w * (i / cols);
      canvas.drawLine(Offset(x, 0), Offset(x, h * 0.70), mullionPaint);
    }
    canvas.drawLine(Offset(0, h * 0.34), Offset(w, h * 0.34), mullionPaint);
  }

  @override
  bool shouldRepaint(covariant _BotanicalShelfBackdropPainter old) =>
      old.skyPhase != skyPhase || old.isDark != isDark || old.tokens != tokens;
}

class _MiniSlotIconBtn extends StatelessWidget {
  const _MiniSlotIconBtn({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.accent,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onTap;
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final disabled = onTap == null;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(QingyaRadius.xs),
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: Icon(
            icon,
            size: 15,
            color: disabled
                ? c.textTertiary.withValues(alpha: 0.35)
                : (accent ?? c.textSecondary),
          ),
        ),
      ),
    );
  }
}

/// 挑选展示架槽位的标本 + 独立花器弹窗。
class _ShowcaseSlotEditorSheet extends StatefulWidget {
  const _ShowcaseSlotEditorSheet({
    required this.garden,
    required this.candidates,
    required this.initialSlot,
    required this.usedKeys,
  });

  final SproutGardenSnapshot garden;
  final List<SproutShowcaseEntry> candidates;
  final SproutShowcaseSlot? initialSlot;
  final Set<String> usedKeys;

  @override
  State<_ShowcaseSlotEditorSheet> createState() =>
      _ShowcaseSlotEditorSheetState();
}

class _ShowcaseSlotEditorSheetState extends State<_ShowcaseSlotEditorSheet> {
  late SproutShowcaseEntry _selectedEntry;
  SproutPot? _customPot;

  @override
  void initState() {
    super.initState();
    _customPot = widget.initialSlot?.pot;
    SproutShowcaseEntry? matched;
    if (widget.initialSlot != null) {
      for (final c in widget.candidates) {
        if (c.specimen.day == widget.initialSlot!.day &&
            c.drawSlot == widget.initialSlot!.drawSlot) {
          matched = c;
          break;
        }
      }
      matched ??= widget.candidates.cast<SproutShowcaseEntry?>().firstWhere(
            (c) => c!.specimen.day == widget.initialSlot!.day,
            orElse: () => null,
          );
    }
    matched ??= widget.candidates.cast<SproutShowcaseEntry?>().firstWhere(
          (c) => !widget.usedKeys.contains('${c!.specimen.day}#${c.drawSlot}'),
          orElse: () => widget.candidates.first,
        );
    _selectedEntry = matched ?? widget.candidates.first;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final unlockedPots = [
      for (final p in widget.garden.pots)
        if (p.unlocked) p.pot,
    ];
    final effectivePot = _customPot ?? widget.garden.profile.equippedPot;

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                widget.initialSlot == null ? '挑选入架标本' : '更换展位标本与花器',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: c.textPrimary,
                ),
              ),
              const Spacer(),
              Text(
                effectivePot.labelZh,
                style: TextStyle(fontSize: 12, color: c.textSecondary),
              ),
            ],
          ),
          const SizedBox(height: 14),
          // 实时搭配预览
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: c.surfaceSubtle,
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(color: c.hairline),
            ),
            child: Row(
              children: [
                QingyaPottedSprout(
                  stage: SproutStage.bloom,
                  variety: _selectedEntry.variety,
                  pot: effectivePot,
                  mood: SproutMood.done,
                  size: 86,
                  animatePotSwap: true,
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            _selectedEntry.variety.labelZh,
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: c.textPrimary,
                            ),
                          ),
                          SproutRarityBadge(rarity: _selectedEntry.variety.rarity),
                        ],
                      ),
                      const SizedBox(height: 5),
                      Text(
                        '${_selectedEntry.specimen.day}${_selectedEntry.drawSlot > 0 ? ' · 第 ${_selectedEntry.drawSlot} 抽' : ''} · ${_selectedEntry.specimen.score} 分',
                        style: TextStyle(
                          fontSize: 12,
                          color: c.textSecondary,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        _customPot == null
                            ? '当前花器跟随温室默认（${widget.garden.profile.equippedPot.labelZh}）'
                            : '独立花器：${_customPot!.labelZh}',
                        style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          Text(
            '独立花器搭配',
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
              FilterPill(
                label: '跟随默认',
                selected: _customPot == null,
                onTap: () => setState(() => _customPot = null),
              ),
              for (final pot in unlockedPots)
                FilterPill(
                  label: pot.labelZh,
                  selected: _customPot == pot,
                  onTap: () => setState(() => _customPot = pot),
                ),
            ],
          ),
          const SizedBox(height: 16),
          Text(
            '选择历史开花标本（${widget.candidates.length} 株可选）',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: c.textSecondary,
            ),
          ),
          const SizedBox(height: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 220),
            child: ListView.separated(
              shrinkWrap: true,
              itemCount: widget.candidates.length,
              separatorBuilder: (_, __) => const SizedBox(height: 6),
              itemBuilder: (context, idx) {
                final cand = widget.candidates[idx];
                final key = '${cand.specimen.day}#${cand.drawSlot}';
                final inUse = widget.usedKeys.contains(key);
                final selected = cand.specimen.day == _selectedEntry.specimen.day &&
                    cand.drawSlot == _selectedEntry.drawSlot;
                return Material(
                  color: Colors.transparent,
                  borderRadius: BorderRadius.circular(QingyaRadius.sm),
                  child: InkWell(
                    onTap: inUse
                        ? null
                        : () => setState(() => _selectedEntry = cand),
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: selected
                            ? c.primarySoft.withValues(alpha: c.isDark ? 0.35 : 0.65)
                            : c.card,
                        borderRadius: BorderRadius.circular(QingyaRadius.sm),
                        border: Border.all(
                          color: selected ? c.primary : c.hairline,
                          width: selected ? 1.2 : 0.8,
                        ),
                      ),
                      child: Opacity(
                        opacity: inUse ? 0.45 : 1.0,
                        child: Row(
                          children: [
                            QingyaPlantArt(
                              stage: SproutStage.bloom,
                              variety: cand.variety,
                              mood: SproutMood.done,
                              size: 30,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    cand.variety.labelZh,
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                      color: c.textPrimary,
                                    ),
                                  ),
                                  Text(
                                    '${cand.specimen.day}${cand.drawSlot > 0 ? ' · 第 ${cand.drawSlot} 抽' : ''} · ${cand.specimen.score} 分',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: c.textTertiary,
                                      fontFeatures: kTabularFigures,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (inUse)
                              Text(
                                '已在架上',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: c.textTertiary,
                                ),
                              )
                            else
                              SproutRarityBadge(rarity: cand.variety.rarity),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('取消'),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: () {
                  Navigator.of(context).pop(
                    SproutShowcaseSlot(
                      day: _selectedEntry.specimen.day,
                      drawSlot: _selectedEntry.drawSlot,
                      pot: _customPot,
                    ),
                  );
                },
                child: const Text('确认陈列'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 快捷单盆独立换花器弹层。
class _SlotPotPickerSheet extends StatefulWidget {
  const _SlotPotPickerSheet({
    required this.garden,
    required this.variety,
    required this.currentCustomPot,
  });

  final SproutGardenSnapshot garden;
  final SproutVariety variety;
  final SproutPot? currentCustomPot;

  @override
  State<_SlotPotPickerSheet> createState() => _SlotPotPickerSheetState();
}

class _SlotPotPickerSheetState extends State<_SlotPotPickerSheet> {
  SproutPot? _picked;

  @override
  void initState() {
    super.initState();
    _picked = widget.currentCustomPot;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final previewPot = _picked ?? widget.garden.profile.equippedPot;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '为「${widget.variety.labelZh}」更换独立花器',
            style: TextStyle(
              fontSize: 15.5,
              fontWeight: FontWeight.w700,
              color: c.textPrimary,
            ),
          ),
          const SizedBox(height: 14),
          Center(
            child: QingyaPottedSprout(
              stage: SproutStage.bloom,
              variety: widget.variety,
              pot: previewPot,
              mood: SproutMood.done,
              size: 108,
              animatePotSwap: true,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            _picked == null
                ? '跟随温室默认（${widget.garden.profile.equippedPot.labelZh}）'
                : _picked!.labelZh,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: c.textSecondary,
            ),
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilterPill(
                label: '跟随默认',
                selected: _picked == null,
                onTap: () => setState(() => _picked = null),
              ),
              for (final p in widget.garden.pots)
                if (p.unlocked)
                  FilterPill(
                    label: p.pot.labelZh,
                    selected: _picked == p.pot,
                    onTap: () => setState(() => _picked = p.pot),
                  ),
            ],
          ),
          const SizedBox(height: 18),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('取消'),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(
                  (followDefault: _picked == null, pot: _picked),
                ),
                child: const Text('保存花器'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
