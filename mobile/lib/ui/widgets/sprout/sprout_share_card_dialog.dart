import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../../data/export/sprout_card_exporter.dart';
import '../../../domain/formatters.dart';
import '../../../domain/sprout_garden.dart';
import '../../../domain/sprout_growth.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../common/sprout_art.dart';
import '../common/sprout_living_stage.dart';
import 'sprout_game_chrome.dart';
import 'sprout_theme_tokens.dart';

/// 以纯温室游戏风格（雕花胡桃木镶黄铜外框 + 暖羊皮纸内页 + 火漆印章）打开单日标本详情与手记弹窗。
Future<void> showSproutDaySpecimenDialog(
  BuildContext context, {
  required SproutDaySpecimen specimen,
  required SproutPot pot,
  required Future<void> Function(String text) onSaveNote,
  Future<void> Function()? onHarvest,
  Future<void> Function(bool nextPinned)? onTogglePin,
  Future<void> Function()? onAddToShelf,
}) {
  return showDialog<void>(
    context: context,
    useRootNavigator: true,
    barrierColor: const Color(0x9A1B110A),
    builder: (ctx) {
      final size = MediaQuery.sizeOf(ctx);
      final reduced = QingyaMotion.isReduced(ctx);
      final maxW = math.min(size.width - 36, 520.0);
      final maxH = math.min(size.height - 56, 650.0);
      return BackdropFilter(
        filter: reduced
            ? ui.ImageFilter.blur(sigmaX: 0, sigmaY: 0)
            : ui.ImageFilter.blur(sigmaX: 4, sigmaY: 4),
        child: Dialog(
          backgroundColor: Colors.transparent,
          elevation: 0,
          insetPadding: const EdgeInsets.all(16),
          child: Theme(
            data: sproutParchmentTheme(),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxW + 16, maxHeight: maxH + 16),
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
                        child: SproutDaySpecimenSheet(
                          specimen: specimen,
                          pot: pot,
                          onSaveNote: onSaveNote,
                          onHarvest: onHarvest,
                          onTogglePin: onTogglePin,
                          onAddToShelf: onAddToShelf,
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    top: 0,
                    right: 0,
                    child: SproutWaxSealCloseButton(
                      tooltip: '关闭标本手记',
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

/// 单日标本详情与手记弹层（供温室主舞台「写手记」与展示架点击快速打开）。
class SproutDaySpecimenSheet extends StatefulWidget {
  const SproutDaySpecimenSheet({
    super.key,
    required this.specimen,
    required this.pot,
    required this.onSaveNote,
    this.onHarvest,
    this.onTogglePin,
    this.onAddToShelf,
  });

  final SproutDaySpecimen specimen;
  final SproutPot pot;
  final Future<void> Function(String text) onSaveNote;
  final Future<void> Function()? onHarvest;
  final Future<void> Function(bool nextPinned)? onTogglePin;
  final Future<void> Function()? onAddToShelf;

  @override
  State<SproutDaySpecimenSheet> createState() => _SproutDaySpecimenSheetState();
}

class _SproutDaySpecimenSheetState extends State<SproutDaySpecimenSheet> {
  late final TextEditingController _noteCtrl;
  late bool _pinned;
  late bool _harvested;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _noteCtrl = TextEditingController(text: widget.specimen.note);
    _pinned = widget.specimen.isPinned;
    _harvested = widget.specimen.isHarvested;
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
    final s = widget.specimen;

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 82,
                height: 82,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: SproutGameColors.parchmentCard,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: SproutGameColors.woodFrame.withValues(alpha: 0.30),
                  ),
                ),
                child: (s.drawPending && s.variety == null)
                    ? const QingyaPropArt(
                        prop: SproutPropKind.mysterySeed,
                        size: 56,
                      )
                    : QingyaPottedSprout(
                        stage: s.stage,
                        variety: s.variety,
                        pot: widget.pot,
                        mood: s.isBloom ? SproutMood.done : SproutMood.idle,
                        size: 72,
                        animate: false,
                      ),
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
                          '${s.day} · ${s.displayName}',
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w800,
                            color: SproutGameColors.inkPrimary,
                          ),
                        ),
                        if (s.effectiveDrawCount > 1)
                          const _InkBadgePill(
                            text: '多株收获',
                            color: SproutGameColors.botanicalAmber,
                          ),
                        if (_harvested)
                          const _InkBadgePill(
                            text: '已收录',
                            color: SproutGameColors.botanicalGreen,
                          ),
                        if (_pinned)
                          const _InkBadgePill(
                            text: '已置顶',
                            color: SproutGameColors.waxSealRed,
                          ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    if (s.variety != null)
                      SproutRarityBadge(rarity: s.variety!.rarity),
                  ],
                ),
              ),
              const SizedBox(width: 16),
            ],
          ),
          if (s.draws.length > 1) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.fromLTRB(10, 9, 10, 10),
              decoration: BoxDecoration(
                color: SproutGameColors.parchmentCard,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: SproutGameColors.woodFrame.withValues(alpha: 0.22),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '当日收获（${s.draws.length} 株）',
                    style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w800,
                      color: SproutGameColors.inkSecondary,
                    ),
                  ),
                  const SizedBox(height: 8),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (var i = 0; i < s.draws.length; i++) ...[
                          if (i > 0) const SizedBox(width: 8),
                          Container(
                            width: 88,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 7,
                            ),
                            decoration: BoxDecoration(
                              color: SproutGameColors.parchmentElevated,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: SproutGameColors.woodFrame
                                    .withValues(alpha: 0.24),
                              ),
                            ),
                            child: Column(
                              children: [
                                QingyaPlantArt(
                                  stage: SproutStage.bloom,
                                  variety: s.draws[i].variety,
                                  mood: SproutMood.done,
                                  size: 46,
                                  glowStrength: 0.25,
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  s.draws[i].variety.labelZh,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w800,
                                    color: SproutGameColors.inkPrimary,
                                  ),
                                ),
                                const SizedBox(height: 1),
                                Text(
                                  '第${s.draws[i].slot}抽 · ${s.draws[i].variety.rarity.labelZh}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w600,
                                    color: SproutGameColors.inkMuted,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            decoration: BoxDecoration(
              color: SproutGameColors.parchmentCard,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: SproutGameColors.woodFrame.withValues(alpha: 0.22),
              ),
            ),
            child: Row(
              children: [
                _SheetStat(label: '成长分', value: '${s.score}'),
                _SheetStat(
                  label: '当日用量',
                  value: formatTokens(s.realUsage, empty: '0'),
                ),
                _SheetStat(label: '有效调用', value: '${s.eventCount} 次'),
                _SheetStat(
                  label: '缓存命中',
                  value: s.cacheHitRate == null
                      ? '—'
                      : '${(s.cacheHitRate! * 100).round()}%',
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
                  _InkBadgePill(
                    text: s.topProject,
                    color: SproutGameColors.inkSecondary,
                  ),
                if (s.topAgent.isNotEmpty)
                  _InkBadgePill(
                    text: s.topAgent,
                    color: SproutGameColors.woodFrame,
                  ),
                for (final t in s.traits)
                  _InkBadgePill(
                    text: t.labelZh,
                    color: SproutGameColors.botanicalGreen,
                  ),
              ],
            ),
          ],
          const SizedBox(height: 12),
          TextField(
            controller: _noteCtrl,
            maxLength: 140,
            maxLines: 2,
            style: const TextStyle(
              fontSize: 13,
              color: SproutGameColors.inkPrimary,
            ),
            decoration: InputDecoration(
              labelText: '当日手记',
              labelStyle: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: SproutGameColors.inkSecondary,
              ),
              hintText: '记一句今天做完的事…',
              hintStyle: const TextStyle(
                fontSize: 12,
                color: SproutGameColors.inkMuted,
              ),
              filled: true,
              fillColor: SproutGameColors.parchmentElevated,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(11),
                borderSide: BorderSide(
                  color: SproutGameColors.woodFrame.withValues(alpha: 0.30),
                ),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(11),
                borderSide: BorderSide(
                  color: SproutGameColors.woodFrame.withValues(alpha: 0.30),
                ),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(11),
                borderSide: const BorderSide(
                  color: SproutGameColors.botanicalGreen,
                  width: 1.5,
                ),
              ),
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (widget.onHarvest != null && !_harvested)
                    SproutGameButton(
                      label: '收录',
                      prop: SproutPropKind.harvestSeal,
                      tone: SproutGameButtonTone.sage,
                      compact: true,
                      onTap: _saving
                          ? null
                          : () async {
                              setState(() => _saving = true);
                              try {
                                await widget.onHarvest!();
                                if (mounted) {
                                  setState(() => _harvested = true);
                                }
                              } finally {
                                if (mounted) setState(() => _saving = false);
                              }
                            },
                    ),
                  if (widget.onTogglePin != null)
                    SproutGameButton(
                      label: _pinned ? '取消置顶' : '置顶花架',
                      icon: _pinned
                          ? Icons.push_pin_rounded
                          : Icons.push_pin_outlined,
                      tone: _pinned
                          ? SproutGameButtonTone.sage
                          : SproutGameButtonTone.parchment,
                      compact: true,
                      onTap: _saving
                          ? null
                          : () async {
                              final next = !_pinned;
                              setState(() => _pinned = next);
                              await widget.onTogglePin!(next);
                            },
                    ),
                  if (widget.onAddToShelf != null && s.isBloom)
                    SproutGameButton(
                      label: '摆上花架',
                      icon: Icons.yard_outlined,
                      tone: SproutGameButtonTone.parchment,
                      compact: true,
                      onTap: _saving ? null : widget.onAddToShelf,
                    ),
                ],
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SproutGameButton(
                    label: '关闭',
                    tone: SproutGameButtonTone.parchment,
                    compact: true,
                    onTap: _saving ? null : () => Navigator.of(context).pop(),
                  ),
                  const SizedBox(width: 8),
                  SproutGameButton(
                    label: _saving ? '保存中…' : '保存手记',
                    icon: Icons.check_rounded,
                    tone: SproutGameButtonTone.wood,
                    compact: true,
                    loading: _saving,
                    onTap: _saving ? null : _submitNote,
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _InkBadgePill extends StatelessWidget {
  const _InkBadgePill({required this.text, required this.color});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(99),
        border: Border.all(color: color.withValues(alpha: 0.36), width: 0.8),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }
}

class _SheetStat extends StatelessWidget {
  const _SheetStat({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w800,
              color: SproutGameColors.inkPrimary,
              fontFeatures: kTabularFigures,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              color: SproutGameColors.inkMuted,
            ),
          ),
        ],
      ),
    );
  }
}

/// 温室博物馆羊皮纸标本典藏卡弹窗（雕花木框 + 实景花房拱窗 + 火漆印章，支持导出高清 PNG 与复制摘要）。
class SproutShareCardDialog extends StatefulWidget {
  const SproutShareCardDialog({
    super.key,
    required this.garden,
    required this.liveGrowth,
    this.activeSkyPhase = GreenhouseSkyPhase.day,
  });

  final SproutGardenSnapshot garden;
  final SproutGrowthState liveGrowth;
  final GreenhouseSkyPhase activeSkyPhase;

  @override
  State<SproutShareCardDialog> createState() => _SproutShareCardDialogState();
}

class _SproutShareCardDialogState extends State<SproutShareCardDialog> {
  final GlobalKey _cardKey = GlobalKey();
  bool _exporting = false;
  String? _statusMsg;
  bool _isError = false;
  SproutCardExportResult? _lastExport;

  Future<void> _copySummary() async {
    final g = widget.garden;
    final live = widget.liveGrowth;
    final text = [
      '轻芽温室 · ${g.today}',
      '今日标本：${live.displayTitle}（${live.score} 分）',
      '温室称号：${g.summary.treeTitle}',
      '累计绽放：${g.summary.totalBlooms} 朵 · 连续活跃 ${g.summary.currentStreak} 天',
      '品种图鉴：${g.unlockedVarietyCount}/${SproutVariety.values.length}',
    ].join('\n');
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    setState(() {
      _isError = false;
      _statusMsg = '已复制标本摘要';
    });
  }

  Future<void> _exportPngCard() async {
    setState(() {
      _exporting = true;
      _isError = false;
    });
    try {
      final boundary =
          _cardKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
      if (boundary == null) {
        throw StateError('无法定位标本卡片画布');
      }
      final img = await boundary.toImage(pixelRatio: kIsWeb ? 2.0 : 3.0);
      final data = await img.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) {
        throw StateError('渲染图片字节失败');
      }
      final pngBytes = data.buffer.asUint8List();
      final dayTag = widget.garden.today.isNotEmpty
          ? widget.garden.today
          : DateTime.now().toIso8601String().substring(0, 10);
      final result = await saveSproutCardPng(
        pngBytes,
        fileName: 'qingya-sprout-$dayTag.png',
      );
      if (!mounted) return;
      setState(() {
        _lastExport = result;
        _statusMsg = result.downloadedInBrowser
            ? '已开始下载：${result.savedPath}'
            : '已保存：${result.savedPath}';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isError = true;
        _statusMsg = '保存失败：$e';
      });
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  SproutSceneBackdrop _backdropFor(GreenhouseSkyPhase phase) => switch (phase) {
        GreenhouseSkyPhase.morning => SproutSceneBackdrop.morning,
        GreenhouseSkyPhase.day => SproutSceneBackdrop.day,
        GreenhouseSkyPhase.dusk => SproutSceneBackdrop.dusk,
        GreenhouseSkyPhase.night => SproutSceneBackdrop.night,
      };

  @override
  Widget build(BuildContext context) {
    final g = widget.garden;
    final live = widget.liveGrowth;
    final todaySpec = g.todaySpecimen;
    final badge = g.profile.featuredBadge;
    final backdrop = _backdropFor(widget.activeSkyPhase);
    final reduced = QingyaMotion.isReduced(context);
    final noteOrPoem = (todaySpec != null && todaySpec.note.trim().isNotEmpty)
        ? '“${todaySpec.note.trim()}”'
        : ((live.isMaxStage && live.variety != null)
            ? live.variety!.poemZh
            : null);

    return BackdropFilter(
      filter: reduced
          ? ui.ImageFilter.blur(sigmaX: 0, sigmaY: 0)
          : ui.ImageFilter.blur(sigmaX: 4, sigmaY: 4),
      child: Dialog(
        elevation: 0,
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        shape: const RoundedRectangleBorder(side: BorderSide.none),
        insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 16),
        child: SafeArea(
          child: Theme(
            data: sproutParchmentTheme(),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 404),
            child: SingleChildScrollView(
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 12, right: 12),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // 可直接导出为高清典藏图卡的木艺镶金羊皮纸植物标本版画
                        RepaintBoundary(
                          key: _cardKey,
                          child: Container(
                            padding: const EdgeInsets.all(7),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(22),
                              gradient: const LinearGradient(
                                begin: Alignment.topLeft,
                                end: Alignment.bottomRight,
                                colors: [
                                  Color(0xFF634127),
                                  Color(0xFF3E2617),
                                  Color(0xFF28180E),
                                ],
                              ),
                              border: Border.all(
                                color: SproutGameColors.brassGold,
                                width: 2.0,
                              ),
                              boxShadow: const [
                                BoxShadow(
                                  color: Color(0x88160B05),
                                  blurRadius: 28,
                                  offset: Offset(0, 12),
                                ),
                              ],
                            ),
                            child: Container(
                              padding: const EdgeInsets.all(6),
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(16),
                                gradient: const LinearGradient(
                                  begin: Alignment.topCenter,
                                  end: Alignment.bottomCenter,
                                  colors: [
                                    Color(0xFFFDF8EC),
                                    Color(0xFFF3E8D1),
                                  ],
                                ),
                              ),
                              child: Container(
                                padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(
                                    color: SproutGameColors.brassGold
                                        .withValues(alpha: 0.62),
                                    width: 1.1,
                                  ),
                                ),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Row(
                                      children: [
                                        const QingyaPropArt(
                                          prop: SproutPropKind.greenhouse,
                                          size: 18,
                                        ),
                                        const SizedBox(width: 6),
                                        const Text(
                                          '轻芽温室 · 标本典藏卡',
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w800,
                                            color: SproutGameColors.inkPrimary,
                                            letterSpacing: 0.3,
                                          ),
                                        ),
                                        const Spacer(),
                                        Text(
                                          g.today,
                                          style: const TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w700,
                                            color: SproutGameColors.inkMuted,
                                            fontFeatures: kTabularFigures,
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 10),
                                    Container(
                                      height: 1,
                                      color: SproutGameColors.woodFrame
                                          .withValues(alpha: 0.18),
                                    ),
                                    const SizedBox(height: 14),
                                    // 实景玻璃花房拱窗标本主视图 + 右下角火漆典藏印章
                                    SizedBox(
                                      width: 214,
                                      height: 196,
                                      child: Stack(
                                        alignment: Alignment.center,
                                        clipBehavior: Clip.none,
                                        children: [
                                          Container(
                                            width: 186,
                                            height: 190,
                                            decoration: BoxDecoration(
                                              borderRadius:
                                                  const BorderRadius.vertical(
                                                top: Radius.circular(93),
                                                bottom: Radius.circular(14),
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
                                              borderRadius:
                                                  const BorderRadius.vertical(
                                                top: Radius.circular(90),
                                                bottom: Radius.circular(11),
                                              ),
                                              child: Stack(
                                                alignment:
                                                    Alignment.bottomCenter,
                                                children: [
                                                  Positioned.fill(
                                                    child: Image.asset(
                                                      backdrop.assetPath,
                                                      fit: BoxFit.cover,
                                                      filterQuality:
                                                          FilterQuality.medium,
                                                      errorBuilder: (_, __, ___) =>
                                                          const ColoredBox(
                                                        color:
                                                            Color(0xFFE7DBC6),
                                                      ),
                                                    ),
                                                  ),
                                                  Positioned(
                                                    left: 0,
                                                    right: 0,
                                                    bottom: 0,
                                                    height: 26,
                                                    child: DecoratedBox(
                                                      decoration: BoxDecoration(
                                                        gradient:
                                                            const LinearGradient(
                                                          begin: Alignment
                                                              .topCenter,
                                                          end: Alignment
                                                              .bottomCenter,
                                                          colors: [
                                                            Color(0xFF9C724A),
                                                            Color(0xFF6D4B2E),
                                                          ],
                                                        ),
                                                        border: Border(
                                                          top: BorderSide(
                                                            color: const Color(
                                                                    0xFFF6DFAB)
                                                                .withValues(
                                                                    alpha: 0.65),
                                                            width: 1.2,
                                                          ),
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                  Positioned(
                                                    bottom: 8,
                                                    child: QingyaPottedSprout(
                                                      stage: live.stage,
                                                      variety: live.variety,
                                                      pot:
                                                          g.profile.equippedPot,
                                                      mood: SproutMood.done,
                                                      size: 146,
                                                      glowStrength: 0.45,
                                                      animate: false,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                          if (badge != null)
                                            Positioned(
                                              top: 10,
                                              right: 6,
                                              child: Container(
                                                padding:
                                                    const EdgeInsets.all(4),
                                                decoration: BoxDecoration(
                                                  shape: BoxShape.circle,
                                                  color: SproutGameColors
                                                      .parchmentElevated,
                                                  border: Border.all(
                                                    color: SproutGameColors
                                                        .brassGold,
                                                    width: 1.4,
                                                  ),
                                                  boxShadow: const [
                                                    BoxShadow(
                                                      color: Color(0x401E1108),
                                                      blurRadius: 6,
                                                      offset: Offset(0, 2),
                                                    ),
                                                  ],
                                                ),
                                                child: QingyaMilestoneBadgeArt(
                                                  badge: badge,
                                                  size: 32,
                                                ),
                                              ),
                                            ),
                                          Positioned(
                                            right: 4,
                                            bottom: 2,
                                            child: Transform.rotate(
                                              angle: -0.14,
                                              child: Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                  horizontal: 7,
                                                  vertical: 4,
                                                ),
                                                decoration: BoxDecoration(
                                                  color: SproutGameColors
                                                      .waxSealRed
                                                      .withValues(alpha: 0.92),
                                                  borderRadius:
                                                      BorderRadius.circular(8),
                                                  border: Border.all(
                                                    color:
                                                        const Color(0xFFF6DFAB),
                                                    width: 1.1,
                                                  ),
                                                  boxShadow: const [
                                                    BoxShadow(
                                                      color: Color(0x40260F0B),
                                                      blurRadius: 6,
                                                      offset: Offset(0, 2),
                                                    ),
                                                  ],
                                                ),
                                                child: const Row(
                                                  mainAxisSize:
                                                      MainAxisSize.min,
                                                  children: [
                                                    QingyaPropArt(
                                                      prop: SproutPropKind
                                                          .harvestSeal,
                                                      size: 14,
                                                    ),
                                                    SizedBox(width: 3),
                                                    Text(
                                                      '典藏',
                                                      style: TextStyle(
                                                        fontSize: 10,
                                                        fontWeight:
                                                            FontWeight.w800,
                                                        color:
                                                            Color(0xFFFFF5E0),
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(height: 12),
                                    Wrap(
                                      spacing: 6,
                                      runSpacing: 4,
                                      alignment: WrapAlignment.center,
                                      crossAxisAlignment:
                                          WrapCrossAlignment.center,
                                      children: [
                                        Text(
                                          live.displayTitle,
                                          style: const TextStyle(
                                            fontSize: 20,
                                            fontWeight: FontWeight.w800,
                                            color: SproutGameColors.inkPrimary,
                                          ),
                                        ),
                                        if (live.isMaxStage &&
                                            live.variety != null)
                                          SproutRarityBadge(
                                            rarity: live.variety!.rarity,
                                          ),
                                      ],
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      '${g.summary.treeTitle} · ${g.profile.equippedPot.labelZh} · ${live.score} 分',
                                      style: const TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w700,
                                        color: SproutGameColors.inkSecondary,
                                        fontFeatures: kTabularFigures,
                                      ),
                                    ),
                                    if (noteOrPoem != null &&
                                        noteOrPoem.isNotEmpty) ...[
                                      const SizedBox(height: 8),
                                      Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 6,
                                        ),
                                        child: Text(
                                          noteOrPoem,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          textAlign: TextAlign.center,
                                          style: const TextStyle(
                                            fontSize: 11.5,
                                            height: 1.42,
                                            color: SproutGameColors.inkMuted,
                                          ),
                                        ),
                                      ),
                                    ],
                                    const SizedBox(height: 12),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 10,
                                      ),
                                      decoration: BoxDecoration(
                                        color: SproutGameColors.parchmentCard,
                                        borderRadius: BorderRadius.circular(11),
                                        border: Border.all(
                                          color: SproutGameColors.woodFrame
                                              .withValues(alpha: 0.22),
                                        ),
                                      ),
                                      child: Row(
                                        children: [
                                          Expanded(
                                            child: _ParchmentCardStat(
                                              label: '累计绽放',
                                              value:
                                                  '${g.summary.totalBlooms} 朵',
                                            ),
                                          ),
                                          Container(
                                            width: 1,
                                            height: 26,
                                            color: SproutGameColors.woodFrame
                                                .withValues(alpha: 0.18),
                                          ),
                                          Expanded(
                                            child: _ParchmentCardStat(
                                              label: '连续活跃',
                                              value:
                                                  '${g.summary.currentStreak} 天',
                                            ),
                                          ),
                                          Container(
                                            width: 1,
                                            height: 26,
                                            color: SproutGameColors.woodFrame
                                                .withValues(alpha: 0.18),
                                          ),
                                          Expanded(
                                            child: _ParchmentCardStat(
                                              label: '品种图鉴',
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
                          ),
                        ),
                        if (_statusMsg != null) ...[
                          const SizedBox(height: 10),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                            decoration: BoxDecoration(
                              color: SproutGameColors.parchmentElevated,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: SproutGameColors.woodFrame
                                    .withValues(alpha: 0.35),
                              ),
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  _statusMsg!,
                                  textAlign: TextAlign.center,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w700,
                                    color: _isError
                                        ? SproutGameColors.waxSealRed
                                        : SproutGameColors.botanicalGreen,
                                  ),
                                ),
                                if (_lastExport != null &&
                                    !_lastExport!.downloadedInBrowser) ...[
                                  const SizedBox(height: 6),
                                  Wrap(
                                    spacing: 8,
                                    alignment: WrapAlignment.center,
                                    children: [
                                      if (_lastExport!.canRevealInFolder)
                                        SproutGameButton(
                                          label: '打开目录',
                                          icon: Icons.folder_open_rounded,
                                          tone: SproutGameButtonTone.parchment,
                                          compact: true,
                                          onTap: () => revealExportedSproutCard(
                                            _lastExport!.savedPath,
                                          ),
                                        ),
                                      SproutGameButton(
                                        label: '复制路径',
                                        icon: Icons.link_rounded,
                                        tone: SproutGameButtonTone.parchment,
                                        compact: true,
                                        onTap: () async {
                                          await Clipboard.setData(
                                            ClipboardData(
                                              text: _lastExport!.savedPath,
                                            ),
                                          );
                                          if (!mounted) return;
                                          setState(
                                            () => _statusMsg = '已复制图片路径',
                                          );
                                        },
                                      ),
                                    ],
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                        const SizedBox(height: 12),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Expanded(
                              child: SproutGameButton(
                                label: '复制摘要',
                                icon: Icons.copy_rounded,
                                tone: SproutGameButtonTone.parchment,
                                expand: true,
                                onTap: _copySummary,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: SproutGameButton(
                                label: _exporting ? '保存中…' : '保存高清图卡',
                                icon: Icons.download_rounded,
                                tone: SproutGameButtonTone.gold,
                                expand: true,
                                loading: _exporting,
                                onTap: _exporting ? null : _exportPngCard,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  Positioned(
                    top: 0,
                    right: 0,
                    child: SproutWaxSealCloseButton(
                      tooltip: '关闭标本典藏卡',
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
}

class _ParchmentCardStat extends StatelessWidget {
  const _ParchmentCardStat({required this.label, required this.value});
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
            fontSize: 14.5,
            fontWeight: FontWeight.w800,
            color: SproutGameColors.inkPrimary,
            fontFeatures: kTabularFigures,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          style: const TextStyle(
            fontSize: 10.5,
            fontWeight: FontWeight.w600,
            color: SproutGameColors.inkMuted,
          ),
        ),
      ],
    );
  }
}
