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
import '../common/sprout_living_stage.dart';
import 'sprout_game_chrome.dart';
import 'sprout_theme_tokens.dart';

/// 打开温室实景花架独立摆位与换盆弹窗（点击两侧花架任意花盆/空位或管理按钮直达）。
Future<void> showSproutShelfSlotDialog(
  BuildContext context, {
  required SproutGardenSnapshot garden,
  required GreenhouseSkyPhase activeSkyPhase,
  required int initialSlotIndex,
  required Future<void> Function(List<SproutShowcaseSlot> slots)
      onSaveShowcaseSlots,
  required void Function(SproutDaySpecimen specimen, SproutPot pot)
      onInspectDay,
}) {
  return showDialog<void>(
    context: context,
    useRootNavigator: true,
    barrierColor: const Color(0x9A1B110A),
    builder: (ctx) => _SproutShelfSlotDialog(
      garden: garden,
      activeSkyPhase: activeSkyPhase,
      initialSlotIndex: initialSlotIndex,
      onSaveShowcaseSlots: onSaveShowcaseSlots,
      onInspectDay: onInspectDay,
    ),
  );
}

class _SproutShelfSlotDialog extends StatefulWidget {
  const _SproutShelfSlotDialog({
    required this.garden,
    required this.activeSkyPhase,
    required this.initialSlotIndex,
    required this.onSaveShowcaseSlots,
    required this.onInspectDay,
  });

  final SproutGardenSnapshot garden;
  final GreenhouseSkyPhase activeSkyPhase;
  final int initialSlotIndex;
  final Future<void> Function(List<SproutShowcaseSlot> slots)
      onSaveShowcaseSlots;
  final void Function(SproutDaySpecimen specimen, SproutPot pot) onInspectDay;

  @override
  State<_SproutShelfSlotDialog> createState() => _SproutShelfSlotDialogState();
}

class _SproutShelfSlotDialogState extends State<_SproutShelfSlotDialog> {
  static const List<String> _kSlotLabels = [
    '左·上',
    '左·中',
    '左·下',
    '右·上',
    '右·中',
  ];

  late List<SproutShowcaseSlot> _draftSlots;
  late int _activeIndex;
  bool _pickingPot = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _draftSlots = [
      for (final e in widget.garden.resolvedShowcaseEntries) e.toSlot(),
    ];
    _activeIndex = widget.initialSlotIndex.clamp(0, kSproutMaxShowcaseSlots - 1);
  }

  SproutSceneBackdrop _backdropFor(GreenhouseSkyPhase phase) => switch (phase) {
        GreenhouseSkyPhase.morning => SproutSceneBackdrop.morning,
        GreenhouseSkyPhase.day => SproutSceneBackdrop.day,
        GreenhouseSkyPhase.dusk => SproutSceneBackdrop.dusk,
        GreenhouseSkyPhase.night => SproutSceneBackdrop.night,
      };

  List<SproutShowcaseEntry> _resolveDraftEntries() {
    final byDay = {for (final d in widget.garden.days) d.day: d};
    final out = <SproutShowcaseEntry>[];
    for (final slot in _draftSlots) {
      final sp = byDay[slot.day];
      if (sp == null || !sp.isBloom || sp.variety == null) continue;
      var v = sp.variety!;
      var resolvedSlot = slot.drawSlot;
      if (slot.drawSlot > 0) {
        for (final d in sp.draws) {
          if (d.slot == slot.drawSlot) {
            v = d.variety;
            break;
          }
        }
      }
      out.add(
        SproutShowcaseEntry(
          specimen: sp,
          variety: v,
          drawSlot: resolvedSlot,
          pot: slot.pot ?? widget.garden.profile.equippedPot,
          customPot: slot.pot,
          isCustomSlot: true,
        ),
      );
    }
    return out;
  }

  /// 为当前槽位选择指定花卉标本（若该标本已在其他槽位，则交换位置，避免重复丢花）。
  void _selectFlower(SproutShowcaseEntry candidate) {
    final candKey = '${candidate.specimen.day}#${candidate.drawSlot}';
    final existingIdx =
        _draftSlots.indexWhere((s) => s.identityKey == candKey);

    setState(() {
      final next = List<SproutShowcaseSlot>.from(_draftSlots);
      if (_activeIndex < next.length) {
        if (existingIdx == _activeIndex) return;
        if (existingIdx >= 0) {
          // 交换两盆花的位置，各自保留独立花盆搭配
          final tmp = next[_activeIndex];
          next[_activeIndex] = next[existingIdx];
          next[existingIdx] = tmp;
        } else {
          // 替换当前槽位的花卉，保留该槽位当前花盆
          next[_activeIndex] = SproutShowcaseSlot(
            day: candidate.specimen.day,
            drawSlot: candidate.drawSlot,
            pot: next[_activeIndex].pot,
          );
        }
      } else {
        // 当前点选的是空位：若该花已在别处则挪到末尾，否则直接新摆一盆
        if (existingIdx >= 0) {
          final moved = next.removeAt(existingIdx);
          next.add(moved);
        } else if (next.length < kSproutMaxShowcaseSlots) {
          next.add(
            SproutShowcaseSlot(
              day: candidate.specimen.day,
              drawSlot: candidate.drawSlot,
            ),
          );
        }
        _activeIndex = math.max(0, next.length - 1);
      }
      _draftSlots = next;
    });
  }

  /// 为当前槽位更换独立花盆（null 表示跟随温室当前主花器）。
  void _selectPot(SproutPot? pot) {
    if (_activeIndex >= _draftSlots.length) {
      // 空位选花盆时，若已有可摆花卉则自动先摆上第一株未入架的开花标本
      final used = {for (final s in _draftSlots) s.identityKey};
      final candidates = widget.garden.allBloomCandidates;
      final firstFree = candidates.cast<SproutShowcaseEntry?>().firstWhere(
            (c) =>
                c != null && !used.contains('${c.specimen.day}#${c.drawSlot}'),
            orElse: () => null,
          );
      if (firstFree == null) return;
      setState(() {
        final next = List<SproutShowcaseSlot>.from(_draftSlots)
          ..add(
            SproutShowcaseSlot(
              day: firstFree.specimen.day,
              drawSlot: firstFree.drawSlot,
              pot: pot,
            ),
          );
        _draftSlots = next;
        _activeIndex = next.length - 1;
      });
      return;
    }

    setState(() {
      _draftSlots = [
        for (var i = 0; i < _draftSlots.length; i++)
          i == _activeIndex
              ? _draftSlots[i].copyWith(pot: pot, clearPot: pot == null)
              : _draftSlots[i],
      ];
    });
  }

  void _removeActiveSlot() {
    if (_activeIndex >= _draftSlots.length) return;
    setState(() {
      final next = List<SproutShowcaseSlot>.from(_draftSlots)
        ..removeAt(_activeIndex);
      _draftSlots = next;
      if (_activeIndex >= next.length && next.isNotEmpty) {
        _activeIndex = next.length - 1;
      }
    });
  }

  Future<void> _saveSlots(List<SproutShowcaseSlot> slots) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await widget.onSaveShowcaseSlots(slots);
      if (mounted) Navigator.of(context).pop();
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final safePad = MediaQuery.paddingOf(context);
    final availW = math.max(300.0, size.width - safePad.horizontal);
    final availH = math.max(420.0, size.height - safePad.vertical);
    final wide = size.width >= 720;
    final reduced = QingyaMotion.isReduced(context);
    final dialogW = wide
        ? math.min(availW - 64, 820.0)
        : math.min(availW - 24, 520.0);
    final dialogH = wide
        ? math.min(availH - 64, 592.0)
        : math.min(availH - 36, 720.0);

    final entries = _resolveDraftEntries();
    final activeEntry =
        _activeIndex < entries.length ? entries[_activeIndex] : null;
    final activeSlot =
        _activeIndex < _draftSlots.length ? _draftSlots[_activeIndex] : null;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).pop(),
      },
      child: Focus(
        autofocus: true,
        child: BackdropFilter(
          filter: reduced
              ? ImageFilter.blur(sigmaX: 0, sigmaY: 0)
              : ImageFilter.blur(sigmaX: 4, sigmaY: 4),
          child: Dialog(
            backgroundColor: Colors.transparent,
            elevation: 0,
            insetPadding: EdgeInsets.symmetric(
              horizontal: wide ? 16 : 6,
              vertical: wide ? 16 : 10,
            ),
            child: Theme(
              data: sproutParchmentTheme(),
              child: SizedBox(
                width: dialogW,
                height: dialogH,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    // 雕花胡桃木镶黄铜外框 + 暖羊皮纸内页
                    Positioned.fill(
                      top: 10,
                      right: 10,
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
                              blurRadius: 28,
                              offset: Offset(0, 12),
                            ),
                          ],
                        ),
                        child: Container(
                          padding: EdgeInsets.fromLTRB(
                            wide ? 18 : 14,
                            14,
                            wide ? 18 : 14,
                            14,
                          ),
                          decoration: BoxDecoration(
                            color: SproutGameColors.parchment,
                            borderRadius: BorderRadius.circular(15),
                            border: Border.all(
                              color: SproutGameColors.woodFrame
                                  .withValues(alpha: 0.35),
                              width: 1.0,
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              _buildHeader(entries.length),
                              const SizedBox(height: 10),
                              _buildSlotStrip(entries, compact: !wide),
                              const SizedBox(height: 10),
                              Expanded(
                                child: wide
                                    ? Row(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [
                                          SizedBox(
                                            width: 248,
                                            child: _buildPreviewColumn(
                                              activeEntry,
                                              activeSlot,
                                              compact: false,
                                            ),
                                          ),
                                          Container(
                                            width: 1,
                                            margin: const EdgeInsets.symmetric(
                                              horizontal: 16,
                                            ),
                                            color: SproutGameColors.woodFrame
                                                .withValues(alpha: 0.18),
                                          ),
                                          Expanded(
                                            child: _buildPickerColumn(
                                              entries,
                                              activeEntry,
                                              activeSlot,
                                              compact: false,
                                            ),
                                          ),
                                        ],
                                      )
                                    : Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [
                                          _buildPreviewColumn(
                                            activeEntry,
                                            activeSlot,
                                            compact: true,
                                          ),
                                          const SizedBox(height: 10),
                                          Expanded(
                                            child: _buildPickerColumn(
                                              entries,
                                              activeEntry,
                                              activeSlot,
                                              compact: true,
                                            ),
                                          ),
                                        ],
                                      ),
                              ),
                              const SizedBox(height: 10),
                              Container(
                                height: 1,
                                color: SproutGameColors.woodFrame
                                    .withValues(alpha: 0.18),
                              ),
                              const SizedBox(height: 10),
                              _buildFooter(entries.length),
                            ],
                          ),
                        ),
                      ),
                    ),

                    // 右上角火漆关闭印章
                    Positioned(
                      top: 0,
                      right: 0,
                      child: SproutWaxSealCloseButton(
                        tooltip: '关闭花架摆位',
                        onTap: () => Navigator.of(context).pop(),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(int placedCount) {
    return Row(
      children: [
        const QingyaPropArt(prop: SproutPropKind.potRack, size: 24),
        const SizedBox(width: 8),
        const Expanded(
          child: Text(
            '精选花架摆位',
            style: TextStyle(
              fontSize: 16.5,
              fontWeight: FontWeight.w800,
              color: SproutGameColors.inkPrimary,
            ),
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
          decoration: BoxDecoration(
            color: const Color(0x1C477857),
            borderRadius: BorderRadius.circular(99),
            border: Border.all(
              color: SproutGameColors.botanicalGreen.withValues(alpha: 0.35),
            ),
          ),
          child: Text(
            '已摆 $placedCount / $kSproutMaxShowcaseSlots',
            style: const TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w800,
              color: SproutGameColors.botanicalGreen,
              fontFeatures: kTabularFigures,
            ),
          ),
        ),
        const SizedBox(width: 18),
      ],
    );
  }

  Widget _buildSlotStrip(
    List<SproutShowcaseEntry> entries, {
    required bool compact,
  }) {
    return Row(
      children: [
        for (var i = 0; i < kSproutMaxShowcaseSlots; i++) ...[
          if (i > 0) SizedBox(width: compact ? 4 : 6),
          Expanded(
            child: _SlotRibbonTab(
              label: _kSlotLabels[i],
              entry: i < entries.length ? entries[i] : null,
              selected: i == _activeIndex,
              compact: compact,
              onTap: () {
                qingyaHapticSelection();
                setState(() => _activeIndex = i);
              },
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildPreviewColumn(
    SproutShowcaseEntry? entry,
    SproutShowcaseSlot? slot, {
    required bool compact,
  }) {
    final backdrop = _backdropFor(widget.activeSkyPhase);
    final activePot = slot?.pot ?? widget.garden.profile.equippedPot;

    if (compact) {
      return Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: SproutGameColors.parchmentCard,
          borderRadius: BorderRadius.circular(13),
          border: Border.all(
            color: SproutGameColors.woodFrame.withValues(alpha: 0.24),
          ),
        ),
        child: Row(
          children: [
            Container(
              width: 78,
              height: 78,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFF6B482B), width: 1.8),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: Stack(
                  alignment: Alignment.bottomCenter,
                  children: [
                    Positioned.fill(
                      child: Image.asset(
                        backdrop.assetPath,
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) =>
                            const ColoredBox(color: Color(0xFFE7DBC6)),
                      ),
                    ),
                    if (entry != null)
                      QingyaPottedSprout(
                        stage: SproutStage.bloom,
                        variety: entry.variety,
                        pot: entry.pot,
                        size: 72,
                        animate: false,
                      )
                    else
                      const Center(
                        child: Icon(
                          Icons.add_rounded,
                          size: 24,
                          color: Colors.white70,
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry != null
                        ? entry.variety.labelZh
                        : '${_kSlotLabels[_activeIndex]} · 空花位',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w800,
                      color: SproutGameColors.inkPrimary,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    entry != null
                        ? '${entry.specimen.day} · ${slot?.pot == null ? '跟随主花器' : activePot.labelZh}'
                        : '点选下方花卉即可摆上',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: SproutGameColors.inkSecondary,
                    ),
                  ),
                  if (entry != null) ...[
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        SproutGameButton(
                          label: '手记',
                          tone: SproutGameButtonTone.parchment,
                          compact: true,
                          onTap: () =>
                              widget.onInspectDay(entry.specimen, entry.pot),
                        ),
                        SproutGameButton(
                          label: '撤下',
                          tone: SproutGameButtonTone.crimson,
                          compact: true,
                          onTap: _removeActiveSlot,
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Center(
          child: Container(
            width: 216,
            height: 224,
            decoration: BoxDecoration(
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(108),
                bottom: Radius.circular(16),
              ),
              border: Border.all(
                color: const Color(0xFF6B482B),
                width: 2.6,
              ),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x3024150A),
                  blurRadius: 10,
                  offset: Offset(0, 4),
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(105),
                bottom: Radius.circular(13),
              ),
              child: Stack(
                alignment: Alignment.bottomCenter,
                children: [
                  Positioned.fill(
                    child: Image.asset(
                      backdrop.assetPath,
                      fit: BoxFit.cover,
                      filterQuality: FilterQuality.low,
                      errorBuilder: (_, __, ___) =>
                          const ColoredBox(color: Color(0xFFE7DBC6)),
                    ),
                  ),
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    height: 30,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Color(0xFF9C724A), Color(0xFF6D4B2E)],
                        ),
                        border: Border(
                          top: BorderSide(
                            color: const Color(0xFFF6DFAB)
                                .withValues(alpha: 0.65),
                            width: 1.3,
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (entry != null)
                    Positioned(
                      bottom: 10,
                      child: QingyaPottedSprout(
                        stage: SproutStage.bloom,
                        variety: entry.variety,
                        pot: entry.pot,
                        mood: SproutMood.done,
                        size: 168,
                        animate: false,
                      ),
                    )
                  else
                    const Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.yard_outlined,
                            size: 36,
                            color: Color(0xD8FFF5E0),
                          ),
                          SizedBox(height: 6),
                          Text(
                            '空花位',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                              color: Color(0xF0FFF5E0),
                              shadows: [
                                Shadow(
                                  color: Color(0x881A0E06),
                                  blurRadius: 4,
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  Positioned(
                    top: 12,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 2.5,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xCC3B2516),
                        borderRadius: BorderRadius.circular(99),
                        border: Border.all(
                          color: SproutGameColors.brassHighlight
                              .withValues(alpha: 0.65),
                          width: 0.8,
                        ),
                      ),
                      child: Text(
                        _kSlotLabels[_activeIndex],
                        style: const TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFFFFF4DC),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 12),
        if (entry != null) ...[
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Flexible(
                child: Text(
                  entry.variety.labelZh,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                    color: SproutGameColors.inkPrimary,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              SproutRarityBadge(rarity: entry.variety.rarity),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '${entry.specimen.day} · ${slot?.pot == null ? '跟随主花器（${activePot.labelZh}）' : activePot.labelZh}',
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: SproutGameColors.inkSecondary,
              fontFeatures: kTabularFigures,
            ),
          ),
        ] else ...[
          const Text(
            '右侧点选花卉即可摆上',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: SproutGameColors.inkSecondary,
            ),
          ),
        ],
        const Spacer(),
        Wrap(
          alignment: WrapAlignment.center,
          spacing: 8,
          runSpacing: 8,
          children: [
            if (entry != null)
              SproutGameButton(
                label: '当日手记',
                icon: Icons.menu_book_outlined,
                tone: SproutGameButtonTone.parchment,
                compact: true,
                onTap: () => widget.onInspectDay(entry.specimen, entry.pot),
              ),
            if (entry != null)
              SproutGameButton(
                label: '撤下此盆',
                icon: Icons.close_rounded,
                tone: SproutGameButtonTone.crimson,
                compact: true,
                onTap: _removeActiveSlot,
              ),
          ],
        ),
      ],
    );
  }

  Widget _buildPickerColumn(
    List<SproutShowcaseEntry> entries,
    SproutShowcaseEntry? activeEntry,
    SproutShowcaseSlot? activeSlot, {
    required bool compact,
  }) {
    final candidates = widget.garden.allBloomCandidates;
    final unlockedPots = [
      for (final p in widget.garden.pots)
        if (p.unlocked) p.pot,
    ];
    final slotKeyToIndex = <String, int>{
      for (var i = 0; i < _draftSlots.length; i++) _draftSlots[i].identityKey: i,
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: SproutGameButton(
                label: '选花卉 (${candidates.length})',
                tone: !_pickingPot
                    ? SproutGameButtonTone.wood
                    : SproutGameButtonTone.parchment,
                compact: true,
                expand: true,
                onTap: () => setState(() => _pickingPot = false),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: SproutGameButton(
                label: '换花盆 (${unlockedPots.length})',
                tone: _pickingPot
                    ? SproutGameButtonTone.wood
                    : SproutGameButtonTone.parchment,
                compact: true,
                expand: true,
                onTap: () => setState(() => _pickingPot = true),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Expanded(
          child: !_pickingPot
              ? _buildFlowerGrid(candidates, slotKeyToIndex, compact: compact)
              : _buildPotGrid(unlockedPots, activeSlot, compact: compact),
        ),
      ],
    );
  }

  Widget _buildFlowerGrid(
    List<SproutShowcaseEntry> candidates,
    Map<String, int> slotKeyToIndex, {
    required bool compact,
  }) {
    if (candidates.isEmpty) {
      return const Center(
        child: Text(
          '暂无可摆放的开花标本',
          style: TextStyle(fontSize: 12.5, color: SproutGameColors.inkMuted),
        ),
      );
    }

    return GridView.builder(
      gridDelegate: compact
          ? const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              mainAxisSpacing: 6,
              crossAxisSpacing: 6,
              childAspectRatio: 0.84,
            )
          : const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 146,
              mainAxisSpacing: 8,
              crossAxisSpacing: 8,
              childAspectRatio: 0.88,
            ),
      itemCount: candidates.length,
      itemBuilder: (context, idx) {
        final cand = candidates[idx];
        final key = '${cand.specimen.day}#${cand.drawSlot}';
        final placedAt = slotKeyToIndex[key];
        final isCurrent = placedAt == _activeIndex;
        final isOther = placedAt != null && !isCurrent;
        final dayShort = cand.specimen.day.length >= 10
            ? cand.specimen.day.substring(5)
            : cand.specimen.day;

        return InkWell(
          onTap: () {
            qingyaHapticSelection();
            _selectFlower(cand);
          },
          borderRadius: BorderRadius.circular(11),
          child: Container(
            padding: const EdgeInsets.fromLTRB(6, 6, 6, 5),
            decoration: BoxDecoration(
              color: isCurrent
                  ? const Color(0x24477857)
                  : (isOther
                      ? const Color(0x18C47A24)
                      : SproutGameColors.parchmentCard),
              borderRadius: BorderRadius.circular(11),
              border: Border.all(
                color: isCurrent
                    ? SproutGameColors.botanicalGreen
                    : (isOther
                        ? SproutGameColors.botanicalAmber.withValues(alpha: 0.55)
                        : SproutGameColors.woodFrame.withValues(alpha: 0.22)),
                width: isCurrent ? 1.7 : 0.9,
              ),
            ),
            child: Stack(
              children: [
                Column(
                  children: [
                    Expanded(
                      child: Center(
                        child: QingyaPlantArt(
                          stage: SproutStage.bloom,
                          variety: cand.variety,
                          size: 64,
                        ),
                      ),
                    ),
                    Text(
                      cand.variety.labelZh,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w800,
                        color: SproutGameColors.inkPrimary,
                      ),
                    ),
                    Text(
                      dayShort,
                      style: const TextStyle(
                        fontSize: 10,
                        color: SproutGameColors.inkMuted,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ],
                ),
                if (placedAt != null)
                  Positioned(
                    top: 0,
                    right: 0,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: isCurrent
                            ? SproutGameColors.botanicalGreen
                            : SproutGameColors.botanicalAmber,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        isCurrent ? '当前' : _kSlotLabels[placedAt],
                        style: const TextStyle(
                          fontSize: 9,
                          fontWeight: FontWeight.w800,
                          color: Colors.white,
                          height: 1.1,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildPotGrid(
    List<SproutPot> unlockedPots,
    SproutShowcaseSlot? activeSlot, {
    required bool compact,
  }) {
    final selectedCustomPot = activeSlot?.pot;
    final defaultPot = widget.garden.profile.equippedPot;
    // 第 0 格为「跟随温室当前花器」，其余为已解锁花器
    final total = unlockedPots.length + 1;

    return GridView.builder(
      gridDelegate: compact
          ? const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              mainAxisSpacing: 6,
              crossAxisSpacing: 6,
              childAspectRatio: 0.86,
            )
          : const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 146,
              mainAxisSpacing: 8,
              crossAxisSpacing: 8,
              childAspectRatio: 0.90,
            ),
      itemCount: total,
      itemBuilder: (context, idx) {
        final isFollow = idx == 0;
        final pot = isFollow ? defaultPot : unlockedPots[idx - 1];
        final isSelected = isFollow
            ? (activeSlot != null && selectedCustomPot == null)
            : selectedCustomPot == pot;

        return InkWell(
          onTap: () {
            qingyaHapticSelection();
            _selectPot(isFollow ? null : pot);
          },
          borderRadius: BorderRadius.circular(11),
          child: Container(
            padding: const EdgeInsets.fromLTRB(6, 6, 6, 5),
            decoration: BoxDecoration(
              color: isSelected
                  ? const Color(0x24C47A24)
                  : SproutGameColors.parchmentCard,
              borderRadius: BorderRadius.circular(11),
              border: Border.all(
                color: isSelected
                    ? SproutGameColors.botanicalAmber
                    : SproutGameColors.woodFrame.withValues(alpha: 0.22),
                width: isSelected ? 1.7 : 0.9,
              ),
            ),
            child: Column(
              children: [
                Expanded(
                  child: Center(
                    child: QingyaPotArt(
                      pot: pot,
                      size: 62,
                    ),
                  ),
                ),
                Text(
                  isFollow ? '跟随主花器' : pot.labelZh,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w800,
                    color: SproutGameColors.inkPrimary,
                  ),
                ),
                Text(
                  isSelected
                      ? '已选'
                      : (isFollow ? defaultPot.labelZh : '点击换盆'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: isSelected
                        ? SproutGameColors.botanicalAmber
                        : SproutGameColors.inkMuted,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildFooter(int placedCount) {
    return Row(
      children: [
        SproutGameButton(
          label: '恢复自动',
          tone: SproutGameButtonTone.parchment,
          compact: true,
          onTap: _saving ? null : () => _saveSlots(const []),
        ),
        const Spacer(),
        SproutGameButton(
          label: '取消',
          tone: SproutGameButtonTone.parchment,
          compact: true,
          onTap: _saving ? null : () => Navigator.of(context).pop(),
        ),
        const SizedBox(width: 8),
        SproutGameButton(
          label: _saving ? '保存中…' : '保存花架',
          icon: Icons.check_rounded,
          tone: SproutGameButtonTone.gold,
          compact: true,
          loading: _saving,
          onTap: _saving ? null : () => _saveSlots(_draftSlots),
        ),
      ],
    );
  }
}

class _SlotRibbonTab extends StatelessWidget {
  const _SlotRibbonTab({
    required this.label,
    required this.entry,
    required this.selected,
    required this.compact,
    required this.onTap,
  });

  final String label;
  final SproutShowcaseEntry? entry;
  final bool selected;
  final bool compact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final iconWidget = entry != null
        ? QingyaPottedSprout(
            stage: SproutStage.bloom,
            variety: entry!.variety,
            pot: entry!.pot,
            size: compact ? 22 : 24,
            animate: false,
          )
        : Icon(
            Icons.add_rounded,
            size: compact ? 15 : 16,
            color: selected
                ? SproutGameColors.brassHighlight
                : SproutGameColors.inkMuted,
          );
    final labelWidget = Text(
      label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: compact ? 10.5 : 11.5,
        fontWeight: FontWeight.w800,
        color:
            selected ? const Color(0xFFFFF5E0) : SproutGameColors.inkPrimary,
        height: 1.1,
      ),
    );

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: QingyaMotion.duration(
            context,
            const Duration(milliseconds: 130),
          ),
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 3 : 6,
            vertical: compact ? 4.5 : 5,
          ),
          decoration: BoxDecoration(
            color: selected
                ? const Color(0xFF5A3B24)
                : SproutGameColors.parchmentCard,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: selected
                  ? SproutGameColors.brassGold
                  : SproutGameColors.woodFrame.withValues(alpha: 0.28),
              width: selected ? 1.5 : 0.9,
            ),
          ),
          child: compact
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(height: 22, child: Center(child: iconWidget)),
                    const SizedBox(height: 2),
                    labelWidget,
                  ],
                )
              : Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    iconWidget,
                    const SizedBox(width: 4),
                    Flexible(child: labelWidget),
                  ],
                ),
        ),
      ),
    );
  }
}
