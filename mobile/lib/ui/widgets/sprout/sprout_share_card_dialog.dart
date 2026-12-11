import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../../data/export/sprout_card_exporter.dart';
import '../../../domain/formatters.dart';
import '../../../domain/sprout_garden.dart';
import '../../../domain/sprout_growth.dart';
import '../../../theme/qingya_theme.dart';
import '../common/sprout_art.dart';
import 'sprout_theme_tokens.dart';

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
    final c = context.qingya;
    final s = widget.specimen;

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 76,
                height: 76,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: s.isBloom
                      ? c.done.withValues(alpha: c.isDark ? 0.14 : 0.08)
                      : c.surfaceSubtle,
                  borderRadius: BorderRadius.circular(QingyaRadius.md),
                ),
                child: (s.drawPending && s.variety == null)
                    ? const QingyaPropArt(
                        prop: SproutPropKind.mysterySeed,
                        size: 54,
                      )
                    : QingyaPottedSprout(
                        stage: s.stage,
                        variety: s.variety,
                        pot: widget.pot,
                        mood: s.isBloom ? SproutMood.done : SproutMood.idle,
                        size: 64,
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
                          style: TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w700,
                            color: c.textPrimary,
                          ),
                        ),
                        if (s.effectiveDrawCount > 1)
                          SproutTagPill(
                            text: '共 ${s.effectiveDrawCount} 株',
                            color: c.working,
                            softColor: c.workingSoft,
                          ),
                        if (_harvested)
                          SproutTagPill(
                            text: '已收录',
                            color: c.done,
                            softColor: c.doneSoft,
                          ),
                        if (_pinned)
                          SproutTagPill(
                            text: '置顶',
                            color: c.working,
                            softColor: c.workingSoft,
                          ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    Text(
                      (s.drawPending && s.variety == null)
                          ? '今日成长分已达抽花门槛（150 / 500 / 1200 分），回到温室主舞台即可抽取花朵。'
                          : (s.variety?.poemZh ?? s.stage.descriptionZh),
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.45,
                        color: c.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (s.draws.length > 1) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(QingyaRadius.md),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '当日收获（${s.draws.length} 株）',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: c.textSecondary,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      for (var i = 0; i < s.draws.length; i++) ...[
                        if (i > 0) const SizedBox(width: 8),
                        Expanded(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 7,
                            ),
                            decoration: BoxDecoration(
                              color: c.card,
                              borderRadius:
                                  BorderRadius.circular(QingyaRadius.sm),
                              border: Border.all(color: c.hairline, width: 0.7),
                            ),
                            child: Column(
                              children: [
                                QingyaPlantArt(
                                  stage: SproutStage.bloom,
                                  variety: s.draws[i].variety,
                                  mood: SproutMood.done,
                                  size: 28,
                                  glowStrength: 0.25,
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  s.draws[i].variety.labelZh,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    color: c.textPrimary,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  '第 ${s.draws[i].slot} 抽 · ${s.draws[i].variety.rarity.labelZh}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 10.5,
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
                ],
              ),
            ),
          ],
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            decoration: BoxDecoration(
              color: c.surfaceSubtle,
              borderRadius: BorderRadius.circular(QingyaRadius.md),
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
                  SproutTagPill(
                    text: s.topProject,
                    color: c.textSecondary,
                    softColor: c.surfaceSubtle,
                  ),
                if (s.topAgent.isNotEmpty)
                  SproutTagPill(
                    text: s.topAgent,
                    color: c.primary,
                    softColor: c.primarySoft,
                  ),
                for (final t in s.traits)
                  SproutTagPill(
                    text: t.labelZh,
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
              labelText: '当日手记',
              hintText: '记一句今天做完的事…',
              filled: true,
              fillColor: c.card,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(QingyaRadius.md),
                borderSide: BorderSide(color: c.hairline),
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
                    OutlinedButton.icon(
                      onPressed: _saving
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
                      icon: const QingyaPropArt(
                        prop: SproutPropKind.harvestSeal,
                        size: 15,
                      ),
                      label: const Text('收录'),
                    ),
                  if (widget.onTogglePin != null)
                    OutlinedButton.icon(
                      onPressed: _saving
                          ? null
                          : () async {
                              final next = !_pinned;
                              setState(() => _pinned = next);
                              await widget.onTogglePin!(next);
                            },
                      icon: Icon(
                        _pinned
                            ? Icons.push_pin_rounded
                            : Icons.push_pin_outlined,
                        size: 14,
                        color: _pinned ? c.working : null,
                      ),
                      label: Text(_pinned ? '取消置顶' : '置顶花架'),
                    ),
                  if (widget.onAddToShelf != null && s.isBloom)
                    OutlinedButton.icon(
                      onPressed: _saving ? null : widget.onAddToShelf,
                      icon: const Icon(Icons.yard_outlined, size: 15),
                      label: const Text('摆上花架'),
                    ),
                ],
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextButton(
                    onPressed:
                        _saving ? null : () => Navigator.of(context).pop(),
                    child: const Text('关闭'),
                  ),
                  const SizedBox(width: 6),
                  FilledButton(
                    onPressed: _saving ? null : _submitNote,
                    child: Text(_saving ? '保存中…' : '保存'),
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

class _SheetStat extends StatelessWidget {
  const _SheetStat({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Expanded(
      child: Column(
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
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: c.textTertiary),
          ),
        ],
      ),
    );
  }
}

/// 温室高光标本分享卡弹窗（支持导出高清 PNG 与复制摘要）。
class SproutShareCardDialog extends StatefulWidget {
  const SproutShareCardDialog({
    super.key,
    required this.garden,
    required this.liveGrowth,
  });

  final SproutGardenSnapshot garden;
  final SproutGrowthState liveGrowth;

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

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final g = widget.garden;
    final live = widget.liveGrowth;
    final todaySpec = g.todaySpecimen;
    final poem = (live.isMaxStage && live.variety != null)
        ? live.variety!.poemZh
        : live.stage.descriptionZh;

    return Dialog(
      elevation: 0,
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      shape: const RoundedRectangleBorder(side: BorderSide.none),
      insetPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 20),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              RepaintBoundary(
                key: _cardKey,
                child: Container(
                  padding: const EdgeInsets.all(22),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(20),
                    gradient: const LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        Color(0xFF16241F),
                        Color(0xFF0E1618),
                        Color(0xFF0B1013),
                      ],
                    ),
                    border: Border.all(
                      color: const Color(0xFF4AE4A2).withValues(alpha: 0.28),
                    ),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x66000000),
                        blurRadius: 28,
                        offset: Offset(0, 12),
                      ),
                    ],
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          const Text(
                            '轻芽温室 · 标本典藏卡',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: Color(0xFFA7F3D0),
                              letterSpacing: 0.2,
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
                      Container(
                        width: 140,
                        height: 140,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: RadialGradient(
                            colors: [
                              const Color(0xFF34D399).withValues(alpha: 0.20),
                              Colors.transparent,
                            ],
                          ),
                        ),
                        child: QingyaPottedSprout(
                          stage: live.stage,
                          variety: live.variety,
                          pot: g.profile.equippedPot,
                          mood: SproutMood.done,
                          size: 116,
                          glowStrength: 0.58,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        alignment: WrapAlignment.center,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            live.displayTitle,
                            style: const TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                            ),
                          ),
                          if (live.isMaxStage && live.variety != null)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0x24FBBF24),
                                borderRadius: BorderRadius.circular(99),
                              ),
                              child: Text(
                                live.variety!.rarity.labelZh,
                                style: const TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: Color(0xFFFDE68A),
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '${g.summary.treeTitle} · ${g.profile.equippedPot.labelZh} · ${live.score} 分',
                        style: const TextStyle(
                          fontSize: 11.5,
                          color: Color(0xFFD1D5DB),
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        child: Text(
                          todaySpec != null && todaySpec.note.trim().isNotEmpty
                              ? '“${todaySpec.note.trim()}”'
                              : poem,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: 11.5,
                            height: 1.42,
                            color: Color(0xFF9CA3AF),
                          ),
                        ),
                      ),
                      const SizedBox(height: 14),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.05),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: _DarkCardStat(
                                label: '累计绽放',
                                value: '${g.summary.totalBlooms} 朵',
                              ),
                            ),
                            Expanded(
                              child: _DarkCardStat(
                                label: '连续活跃',
                                value: '${g.summary.currentStreak} 天',
                              ),
                            ),
                            Expanded(
                              child: _DarkCardStat(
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
              if (_statusMsg != null) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: c.cardElevated,
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    border: Border.all(color: c.hairline),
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
                          color: _isError ? c.confirm : c.done,
                        ),
                      ),
                      if (_lastExport != null &&
                          !_lastExport!.downloadedInBrowser) ...[
                        const SizedBox(height: 4),
                        Wrap(
                          spacing: 8,
                          alignment: WrapAlignment.center,
                          children: [
                            if (_lastExport!.canRevealInFolder)
                              TextButton.icon(
                                onPressed: () => revealExportedSproutCard(
                                  _lastExport!.savedPath,
                                ),
                                icon: const Icon(
                                  Icons.folder_open_rounded,
                                  size: 14,
                                ),
                                label: const Text('打开目录'),
                                style: TextButton.styleFrom(
                                  minimumSize: const Size(0, 28),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                  textStyle: const TextStyle(fontSize: 11.5),
                                ),
                              ),
                            TextButton.icon(
                              onPressed: () async {
                                await Clipboard.setData(
                                  ClipboardData(text: _lastExport!.savedPath),
                                );
                                if (!mounted) return;
                                setState(() => _statusMsg = '已复制图片路径');
                              },
                              icon: const Icon(Icons.link_rounded, size: 14),
                              label: const Text('复制路径'),
                              style: TextButton.styleFrom(
                                minimumSize: const Size(0, 28),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                ),
                                textStyle: const TextStyle(fontSize: 11.5),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: _copySummary,
                    icon: const Icon(Icons.copy_rounded, size: 14),
                    label: const Text('复制摘要'),
                  ),
                  FilledButton.icon(
                    onPressed: _exporting ? null : _exportPngCard,
                    icon: const Icon(Icons.download_rounded, size: 15),
                    label: Text(_exporting ? '保存中…' : '保存高清图卡'),
                  ),
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    style: TextButton.styleFrom(
                      foregroundColor: Colors.white.withValues(alpha: 0.85),
                      backgroundColor: Colors.black.withValues(alpha: 0.35),
                    ),
                    child: const Text('关闭'),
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
            fontSize: 14.5,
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
