import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../common/glass_surface.dart';
import '../common/sprout_art.dart';

/// 轻芽温室游戏空间统一暖羊皮纸与可可墨水视觉色板。
/// 无论主应用处于深色还是浅色模式，翻开温室皮革图鉴书或木框羊皮纸手账时，
/// 始终呈现温暖高对比的植物手账纸墨质感，彻底消除深色卡片贴在羊皮纸上的违和感。
class SproutGameColors {
  static const Color inkPrimary = Color(0xFF3A281D);
  static const Color inkSecondary = Color(0xFF6B5342);
  static const Color inkMuted = Color(0xFF8F7661);
  static const Color parchment = Color(0xFFFAF5EA);
  static const Color parchmentCard = Color(0xFFF5ECDC);
  static const Color parchmentElevated = Color(0xFFFDF9F0);
  static const Color parchmentSubtle = Color(0xFFECE1CC);
  static const Color woodFrame = Color(0xFF7B573A);
  static const Color woodBorder = Color(0xFF5A3E2B);
  static const Color brassGold = Color(0xFFC99345);
  static const Color brassHighlight = Color(0xFFF6DFAB);
  static const Color botanicalGreen = Color(0xFF477857);
  static const Color botanicalAmber = Color(0xFFC47A24);
  static const Color waxSealRed = Color(0xFFB5493E);
}

/// 构造温室手账专用的羊皮纸主题（基于 QingyaTheme.light 覆写为暖纸可可墨水色板）。
ThemeData sproutParchmentTheme() {
  final base = QingyaTheme.light();
  final basePalette = base.extension<QingyaPalette>()!;
  final parchmentPalette = basePalette.copyWith(
    brightness: Brightness.light,
    canvas: const Color(0xFFF1E6D2),
    scaffold: SproutGameColors.parchment,
    card: SproutGameColors.parchmentCard,
    cardElevated: SproutGameColors.parchmentElevated,
    surfaceSubtle: SproutGameColors.parchmentSubtle,
    surfaceHover: const Color(0xFFE5D7BE),
    glass: const Color(0xEDFAF4E6),
    glassSubtle: const Color(0xDCF3E9D6),
    glassBorder: const Color(0x99C7AE8A),
    hairline: const Color(0xFFD9C5A7),
    border: const Color(0xFFC7AE89),
    divider: const Color(0xFFDDCBB0),
    textPrimary: SproutGameColors.inkPrimary,
    textSecondary: SproutGameColors.inkSecondary,
    textTertiary: SproutGameColors.inkMuted,
    primary: SproutGameColors.botanicalGreen,
    primaryDark: const Color(0xFF325A40),
    primarySoft: const Color(0x22477857),
    done: const Color(0xFF447551),
    doneSoft: const Color(0x22447551),
    working: SproutGameColors.botanicalAmber,
    workingSoft: const Color(0x26C47A24),
    confirm: SproutGameColors.waxSealRed,
    confirmSoft: const Color(0x22B5493E),
    agentPi: const Color(0xFF7D588F),
    agentPiSoft: const Color(0x227D588F),
    bubbleFill: const Color(0xFFEBE0CB),
  );

  return base.copyWith(
    scaffoldBackgroundColor: Colors.transparent,
    colorScheme: base.colorScheme.copyWith(
      primary: parchmentPalette.primary,
      surface: parchmentPalette.card,
      onSurface: parchmentPalette.textPrimary,
      error: parchmentPalette.confirm,
    ),
    textTheme: base.textTheme.apply(
      bodyColor: parchmentPalette.textPrimary,
      displayColor: parchmentPalette.textPrimary,
    ),
    iconTheme: IconThemeData(color: parchmentPalette.textPrimary, size: 20),
    dividerColor: parchmentPalette.divider,
    extensions: [parchmentPalette],
  );
}

/// 温室游戏按钮视觉色调（雕花木艺 / 鎏金 / 植萃绿 / 羊皮纸 / 火漆红）。
enum SproutGameButtonTone {
  gold,
  wood,
  sage,
  parchment,
  crimson,
}

/// 轻芽温室纯手绘游戏风按钮：
/// - 带立体底沿阴影、顶缘高光与可可墨水描边，按压时呈现温和实体下沉反馈
/// - 彻底取代扁平 Material 胶囊按钮，与皮革手账书页及花房木艺浑然一体
class SproutGameButton extends StatefulWidget {
  const SproutGameButton({
    super.key,
    required this.label,
    required this.onTap,
    this.tone = SproutGameButtonTone.parchment,
    this.icon,
    this.prop,
    this.badgeText,
    this.compact = false,
    this.expand = false,
    this.loading = false,
  });

  final String label;
  final VoidCallback? onTap;
  final SproutGameButtonTone tone;
  final IconData? icon;
  final SproutPropKind? prop;
  final String? badgeText;
  final bool compact;
  final bool expand;
  final bool loading;

  @override
  State<SproutGameButton> createState() => _SproutGameButtonState();
}

class _SproutGameButtonState extends State<SproutGameButton> {
  bool _hovered = false;
  bool _pressed = false;

  ({
    Color top,
    Color bottom,
    Color border,
    Color bevel,
    Color text,
    Color highlight,
  }) _colors(bool disabled) {
    if (disabled) {
      return (
        top: const Color(0xFFE6DCCB),
        bottom: const Color(0xFFD7C9B3),
        border: const Color(0xFF9F8972),
        bevel: const Color(0xFFBBA88F),
        text: const Color(0xFF8B7662),
        highlight: const Color(0x55FFFBF0),
      );
    }
    return switch (widget.tone) {
      SproutGameButtonTone.gold => (
          top: const Color(0xFFF3C669),
          bottom: const Color(0xFFC8862E),
          border: const Color(0xFF6B421A),
          bevel: const Color(0xFF8B581E),
          text: const Color(0xFF341E0A),
          highlight: const Color(0x99FFF7D6),
        ),
      SproutGameButtonTone.wood => (
          top: const Color(0xFF8C6242),
          bottom: const Color(0xFF63422B),
          border: const Color(0xFF3E2617),
          bevel: const Color(0xFF422918),
          text: const Color(0xFFFFF7E9),
          highlight: const Color(0x52EBC99E),
        ),
      SproutGameButtonTone.sage => (
          top: const Color(0xFF5C916C),
          bottom: const Color(0xFF3D6B4C),
          border: const Color(0xFF284733),
          bevel: const Color(0xFF2C5038),
          text: const Color(0xFFF9FBF5),
          highlight: const Color(0x66C6E8CE),
        ),
      SproutGameButtonTone.crimson => (
          top: const Color(0xFFC95A4E),
          bottom: const Color(0xFF993930),
          border: const Color(0xFF5D211B),
          bevel: const Color(0xFF6E2720),
          text: const Color(0xFFFFF6F2),
          highlight: const Color(0x66F5B3AA),
        ),
      SproutGameButtonTone.parchment => (
          top: const Color(0xFFFFFAF0),
          bottom: const Color(0xFFECDFC7),
          border: const Color(0xFF7B593D),
          bevel: const Color(0xFFAC8B68),
          text: SproutGameColors.inkPrimary,
          highlight: const Color(0xB8FFFFFF),
        ),
    };
  }

  @override
  Widget build(BuildContext context) {
    final disabled = widget.onTap == null || widget.loading;
    final p = _colors(disabled);
    final padH = widget.compact ? 10.0 : 14.0;
    final padV = widget.compact ? 6.0 : 8.5;
    final pressOffset = _pressed && !disabled ? 1.8 : 0.0;

    final body = MouseRegion(
      cursor: disabled ? SystemMouseCursors.basic : SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() {
        _hovered = false;
        _pressed = false;
      }),
      child: GestureDetector(
        onTapDown: disabled ? null : (_) => setState(() => _pressed = true),
        onTapUp: disabled ? null : (_) => setState(() => _pressed = false),
        onTapCancel: disabled ? null : () => setState(() => _pressed = false),
        onTap: disabled
            ? null
            : () {
                qingyaHapticSelection();
                widget.onTap!();
              },
        child: AnimatedContainer(
          duration: QingyaMotion.duration(
            context,
            const Duration(milliseconds: 110),
          ),
          transform: Matrix4.translationValues(0, pressOffset, 0),
          padding: EdgeInsets.symmetric(horizontal: padH, vertical: padV),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(11),
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                _hovered && !disabled
                    ? Color.lerp(p.top, Colors.white, 0.09)!
                    : p.top,
                p.bottom,
              ],
            ),
            border: Border.all(
              color: _hovered && !disabled
                  ? Color.lerp(p.border, SproutGameColors.brassGold, 0.35)!
                  : p.border,
              width: 1.35,
            ),
            boxShadow: [
              if (!_pressed || disabled)
                BoxShadow(
                  color: p.bevel,
                  offset: const Offset(0, 2.2),
                  blurRadius: 0,
                ),
              BoxShadow(
                color: const Color(0x2A23150B),
                offset: Offset(0, _pressed ? 1 : 3.5),
                blurRadius: _pressed ? 2 : 6,
              ),
            ],
          ),
          child: Stack(
            clipBehavior: Clip.none,
            alignment: Alignment.center,
            children: [
              // 顶部细腻高光边线
              Positioned(
                top: -padV + 1.2,
                left: -padH + 6,
                right: -padH + 6,
                child: IgnorePointer(
                  child: Container(
                    height: 1.2,
                    decoration: BoxDecoration(
                      color: p.highlight,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
              ),
              Row(
                mainAxisSize: widget.expand ? MainAxisSize.max : MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (widget.loading) ...[
                    SizedBox(
                      width: widget.compact ? 12 : 14,
                      height: widget.compact ? 12 : 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: p.text,
                      ),
                    ),
                    const SizedBox(width: 6),
                  ] else if (widget.prop != null) ...[
                    QingyaPropArt(
                      prop: widget.prop!,
                      size: widget.compact ? 17 : 20,
                    ),
                    const SizedBox(width: 5),
                  ] else if (widget.icon != null) ...[
                    Icon(
                      widget.icon,
                      size: widget.compact ? 14 : 16,
                      color: p.text,
                    ),
                    const SizedBox(width: 5),
                  ],
                  Flexible(
                    child: Text(
                      widget.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: widget.compact ? 11.5 : 12.5,
                        fontWeight: FontWeight.w700,
                        color: p.text,
                        height: 1.15,
                        letterSpacing: 0.2,
                      ),
                    ),
                  ),
                  if (widget.badgeText != null) ...[
                    const SizedBox(width: 5),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5.5,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        widget.badgeText!,
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w800,
                          color: p.text,
                          fontFeatures: kTabularFigures,
                          height: 1.1,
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
    );

    if (widget.expand) {
      return SizedBox(width: double.infinity, child: body);
    }
    return body;
  }
}

/// 书页内手绘印章/丝带筛选标签（墨线框 + 选中暖金底色，贴合纸页质感）。
class SproutGameRibbonChip extends StatelessWidget {
  const SproutGameRibbonChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.accent,
    this.countText,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Color? accent;
  final String? countText;

  @override
  Widget build(BuildContext context) {
    final activeColor = accent ?? SproutGameColors.botanicalGreen;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: () {
          qingyaHapticSelection();
          onTap();
        },
        child: AnimatedContainer(
          duration: QingyaMotion.duration(
            context,
            const Duration(milliseconds: 130),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
          decoration: BoxDecoration(
            color: selected
                ? activeColor.withValues(alpha: 0.18)
                : const Color(0x0D6B4F35),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: selected
                  ? activeColor.withValues(alpha: 0.72)
                  : SproutGameColors.woodFrame.withValues(alpha: 0.28),
              width: selected ? 1.25 : 0.9,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                  color: selected ? activeColor : SproutGameColors.inkSecondary,
                  height: 1.1,
                ),
              ),
              if (countText != null) ...[
                const SizedBox(width: 4),
                Text(
                  countText!,
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: selected
                        ? activeColor.withValues(alpha: 0.85)
                        : SproutGameColors.inkMuted,
                    fontFeatures: kTabularFigures,
                    height: 1.1,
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

/// 书页/花亭右上角压纹朱红火漆关闭印章按钮（置于皮革边角，绝不遮挡书页内角枝叶花纹）。
class SproutWaxSealCloseButton extends StatefulWidget {
  const SproutWaxSealCloseButton({
    super.key,
    required this.onTap,
    this.tooltip = '合上手账',
  });

  final VoidCallback onTap;
  final String tooltip;

  @override
  State<SproutWaxSealCloseButton> createState() =>
      _SproutWaxSealCloseButtonState();
}

class _SproutWaxSealCloseButtonState extends State<SproutWaxSealCloseButton> {
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() {
          _hovered = false;
          _pressed = false;
        }),
        child: GestureDetector(
          onTapDown: (_) => setState(() => _pressed = true),
          onTapUp: (_) => setState(() => _pressed = false),
          onTapCancel: () => setState(() => _pressed = false),
          onTap: () {
            qingyaHapticSelection();
            widget.onTap();
          },
          child: AnimatedContainer(
            duration: QingyaMotion.duration(
              context,
              const Duration(milliseconds: 120),
            ),
            width: 38,
            height: 38,
            transform: Matrix4.translationValues(0, _pressed ? 1.5 : 0, 0),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                center: const Alignment(-0.28, -0.32),
                radius: 0.9,
                colors: [
                  _hovered ? const Color(0xFFD96457) : const Color(0xFFC85448),
                  const Color(0xFF933229),
                ],
              ),
              border: Border.all(
                color: const Color(0xFFF3D598),
                width: 1.8,
              ),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x55220C09),
                  blurRadius: 8,
                  offset: Offset(0, 3),
                ),
              ],
            ),
            alignment: Alignment.center,
            child: const Icon(
              Icons.close_rounded,
              size: 19,
              color: Color(0xFFFFF5E8),
            ),
          ),
        ),
      ),
    );
  }
}

/// 温室顶栏右侧雕花胡桃木与黄铜边框的统一工具托盘（与左上角状态丝带同源质感，优雅不零散）。
class SproutTopUtilityPlaque extends StatelessWidget {
  const SproutTopUtilityPlaque({
    super.key,
    required this.children,
  });

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(2.5),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        gradient: const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Color(0xFF9E7246),
            Color(0xFF6B482B),
          ],
        ),
        border: Border.all(
          color: const Color(0xFF472C19),
          width: 1.4,
        ),
        boxShadow: const [
          BoxShadow(
            color: Color(0x4F1E1208),
            blurRadius: 10,
            offset: Offset(0, 3),
          ),
        ],
      ),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(11.5),
          gradient: const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Color(0xFFFDF8EB),
              Color(0xFFF2E4CA),
            ],
          ),
          border: Border.all(
            color: const Color(0xFFD9AE64),
            width: 1.1,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: children,
        ),
      ),
    );
  }
}

/// 温室顶栏右侧雕花木艺工具按钮（融入统一木艺黄铜托盘，温和暖金反馈、无夸大缩放）。
class SproutBrassMedallionButton extends StatefulWidget {
  const SproutBrassMedallionButton({
    super.key,
    required this.onTap,
    required this.semanticLabel,
    this.prop,
    this.icon,
    this.label,
    this.loading = false,
    this.standalone = false,
    this.compact = false,
  });

  final VoidCallback? onTap;
  final String semanticLabel;
  final SproutPropKind? prop;
  final IconData? icon;
  final String? label;
  final bool loading;
  final bool standalone;
  final bool compact;

  @override
  State<SproutBrassMedallionButton> createState() =>
      _SproutBrassMedallionButtonState();
}

class _SproutBrassMedallionButtonState
    extends State<SproutBrassMedallionButton> {
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final disabled = widget.onTap == null || widget.loading;
    final core = AnimatedContainer(
      duration: QingyaMotion.duration(
        context,
        const Duration(milliseconds: 110),
      ),
      height: widget.compact ? 30 : 34,
      padding: EdgeInsets.symmetric(
        horizontal: widget.label != null ? 9 : (widget.compact ? 5.5 : 7),
      ),
      constraints: const BoxConstraints(minWidth: 34),
      transform: Matrix4.translationValues(0, _pressed ? 1.2 : 0, 0),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(9),
        color: _hovered
            ? const Color(0x28C99345)
            : (widget.standalone ? const Color(0xFFF8F0DF) : Colors.transparent),
        border: Border.all(
          color: _hovered
              ? SproutGameColors.brassGold.withValues(alpha: 0.72)
              : (widget.standalone
                  ? SproutGameColors.woodFrame
                  : Colors.transparent),
          width: widget.standalone ? 1.4 : 1.0,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (widget.loading)
            const SizedBox(
              width: 15,
              height: 15,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: SproutGameColors.woodFrame,
              ),
            )
          else if (widget.prop != null)
            QingyaPropArt(prop: widget.prop!, size: 22)
          else if (widget.icon != null)
            Icon(
              widget.icon,
              size: 17,
              color: SproutGameColors.inkPrimary,
            ),
          if (widget.label != null) ...[
            const SizedBox(width: 5),
            Text(
              widget.label!,
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: SproutGameColors.inkPrimary,
                height: 1.1,
              ),
            ),
          ],
        ],
      ),
    );

    return Semantics(
      button: true,
      label: widget.semanticLabel,
      child: MouseRegion(
        cursor: disabled ? SystemMouseCursors.basic : SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() {
          _hovered = false;
          _pressed = false;
        }),
        child: GestureDetector(
          onTapDown: disabled ? null : (_) => setState(() => _pressed = true),
          onTapUp: disabled ? null : (_) => setState(() => _pressed = false),
          onTapCancel: disabled ? null : () => setState(() => _pressed = false),
          onTap: disabled
              ? null
              : () {
                  qingyaHapticSelection();
                  widget.onTap!();
                },
          child: widget.standalone
              ? SproutTopUtilityPlaque(children: [core])
              : core,
        ),
      ),
    );
  }
}

/// 温室顶部游戏态木艺黄铜状态丝带（基于 ui_hud_ribbon.png，内距避让两端卷轴花饰，交互沉稳无弹窗遮挡）。
class SproutGameHudRibbon extends StatefulWidget {
  const SproutGameHudRibbon({
    super.key,
    required this.title,
    required this.treeLevel,
    required this.totalBlooms,
    required this.streak,
    required this.todayScore,
    required this.compact,
    this.onTap,
  });

  final String title;
  final int treeLevel;
  final int totalBlooms;
  final int streak;
  final int todayScore;
  final bool compact;
  final VoidCallback? onTap;

  @override
  State<SproutGameHudRibbon> createState() => _SproutGameHudRibbonState();
}

class _SproutGameHudRibbonState extends State<SproutGameHudRibbon> {
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final textScale = MediaQuery.textScalerOf(context).scale(1.0);
    final h = (widget.compact ? 44.0 : 56.0) * textScale.clamp(1.0, 1.25);

    return Semantics(
      button: true,
      label: '打开温室手账目录',
      child: MouseRegion(
        cursor: widget.onTap != null
            ? SystemMouseCursors.click
            : MouseCursor.defer,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() {
          _hovered = false;
          _pressed = false;
        }),
        child: GestureDetector(
          onTapDown:
              widget.onTap == null ? null : (_) => setState(() => _pressed = true),
          onTapUp:
              widget.onTap == null ? null : (_) => setState(() => _pressed = false),
          onTapCancel:
              widget.onTap == null ? null : () => setState(() => _pressed = false),
          onTap: widget.onTap == null
              ? null
              : () {
                  qingyaHapticSelection();
                  widget.onTap!();
                },
          child: AnimatedContainer(
            duration: QingyaMotion.duration(
              context,
              const Duration(milliseconds: 120),
            ),
            height: h,
            transform: Matrix4.translationValues(0, _pressed ? 1.2 : 0, 0),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(18),
              boxShadow: _hovered
                  ? const [
                      BoxShadow(
                        color: Color(0x40E2B15B),
                        blurRadius: 12,
                        spreadRadius: 0.5,
                      ),
                    ]
                  : null,
            ),
            child: Stack(
              alignment: Alignment.center,
              children: [
                Positioned.fill(
                  child: Image.asset(
                    SproutGameUiSkin.hudRibbon.assetPath,
                    fit: BoxFit.fill,
                    filterQuality: FilterQuality.medium,
                    errorBuilder: (_, __, ___) => DecoratedBox(
                      decoration: BoxDecoration(
                        color: SproutGameColors.parchmentElevated,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: SproutGameColors.woodFrame,
                          width: 2,
                        ),
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: widget.compact ? 16 : 42,
                    vertical: widget.compact ? 4 : 6,
                  ),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.center,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        QingyaPropArt(
                          prop: SproutPropKind.greenhouse,
                          size: widget.compact ? 20 : 23,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          widget.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: widget.compact ? 13 : 14,
                            fontWeight: FontWeight.w700,
                            color: SproutGameColors.inkPrimary,
                            height: 1.1,
                          ),
                        ),
                        const SizedBox(width: 8),
                        _HudStatChip(
                          text: 'Lv.${widget.treeLevel}',
                          fg: SproutGameColors.botanicalAmber,
                          bg: const Color(0x28C47A24),
                        ),
                        if (!widget.compact) ...[
                          const SizedBox(width: 6),
                          _HudStatChip(
                            text: '${widget.totalBlooms} 朵',
                            fg: SproutGameColors.botanicalGreen,
                            bg: const Color(0x20477857),
                          ),
                          const SizedBox(width: 6),
                          _HudStatChip(
                            text: '${widget.streak} 天',
                            fg: SproutGameColors.inkSecondary,
                            bg: const Color(0x1C6B5342),
                          ),
                          const SizedBox(width: 6),
                          _HudStatChip(
                            text: '${widget.todayScore} 分',
                            fg: SproutGameColors.inkPrimary,
                            bg: const Color(0x183A281D),
                          ),
                        ],
                      ],
                    ),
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

class _HudStatChip extends StatelessWidget {
  const _HudStatChip({
    required this.text,
    required this.fg,
    required this.bg,
  });

  final String text;
  final Color fg;
  final Color bg;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: fg,
          height: 1.1,
          fontFeatures: kTabularFigures,
        ),
      ),
    );
  }
}

/// 温室羊皮纸花语气泡（基于 ui_whisper_bubble.png）。
class SproutGameWhisperBubble extends StatelessWidget {
  const SproutGameWhisperBubble({
    super.key,
    required this.text,
    required this.maxWidth,
    this.onTap,
  });

  final String text;
  final double maxWidth;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth, minHeight: 54),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(22),
          child: Stack(
            alignment: Alignment.center,
            children: [
              Positioned.fill(
                child: Image.asset(
                  SproutGameUiSkin.whisperBubble.assetPath,
                  fit: BoxFit.fill,
                  filterQuality: FilterQuality.medium,
                  errorBuilder: (_, __, ___) => DecoratedBox(
                    decoration: BoxDecoration(
                      color: SproutGameColors.parchmentElevated,
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(
                        color: SproutGameColors.woodBorder,
                        width: 1.4,
                      ),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(26, 10, 26, 17),
                child: AnimatedSwitcher(
                  duration: QingyaMotion.duration(
                    context,
                    const Duration(milliseconds: 240),
                  ),
                  child: Text(
                    text,
                    key: ValueKey(text),
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: SproutGameColors.inkPrimary,
                      height: 1.32,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 场景内可点击手绘物件热区：悬停轻浮、按压回弹、可选柔和金光提示与底部小木牌标签。
class SproutScenePropHotspot extends StatefulWidget {
  const SproutScenePropHotspot({
    super.key,
    required this.child,
    required this.tooltip,
    this.label,
    this.badgeText,
    this.glowColor,
    this.pulseGlow = false,
    this.highlighted = false,
    this.onTap,
  });

  final Widget child;
  final String tooltip;
  final String? label;
  final String? badgeText;
  final Color? glowColor;
  final bool pulseGlow;
  final bool highlighted;
  final VoidCallback? onTap;

  @override
  State<SproutScenePropHotspot> createState() => _SproutScenePropHotspotState();
}

class _SproutScenePropHotspotState extends State<SproutScenePropHotspot>
    with SingleTickerProviderStateMixin {
  bool _hovered = false;
  bool _pressed = false;
  late final AnimationController _pulseCtrl;

  @override
  void initState() {
    super.initState();
    _pulseCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2200),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncPulse();
  }

  @override
  void didUpdateWidget(covariant SproutScenePropHotspot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pulseGlow != widget.pulseGlow) {
      _syncPulse();
    }
  }

  void _syncPulse() {
    final reduced = QingyaMotion.isReduced(context);
    if (widget.pulseGlow && !reduced) {
      if (!_pulseCtrl.isAnimating) {
        _pulseCtrl.repeat(reverse: true);
      }
    } else {
      if (_pulseCtrl.isAnimating) {
        _pulseCtrl.stop();
      }
      _pulseCtrl.value = 0.5;
    }
  }

  @override
  void dispose() {
    _pulseCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scale = _pressed ? 0.96 : (_hovered ? 1.02 : 1.0);

    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 650),
      child: MouseRegion(
        cursor: widget.onTap != null
            ? SystemMouseCursors.click
            : MouseCursor.defer,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() {
          _hovered = false;
          _pressed = false;
        }),
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTapDown:
              widget.onTap == null ? null : (_) => setState(() => _pressed = true),
          onTapUp:
              widget.onTap == null ? null : (_) => setState(() => _pressed = false),
          onTapCancel:
              widget.onTap == null ? null : () => setState(() => _pressed = false),
          onTap: widget.onTap == null
              ? null
              : () {
                  qingyaHapticSelection();
                  widget.onTap!();
                },
          child: AnimatedScale(
            scale: scale,
            duration: QingyaMotion.duration(
              context,
              const Duration(milliseconds: 140),
            ),
            curve: Curves.easeOutCubic,
            child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Stack(
                    clipBehavior: Clip.none,
                    alignment: Alignment.center,
                    children: [
                      if (widget.glowColor != null &&
                          (widget.pulseGlow || _hovered || widget.highlighted))
                        AnimatedBuilder(
                          animation: _pulseCtrl,
                          builder: (context, _) {
                            final pulse = widget.pulseGlow
                                ? (0.34 + 0.30 * math.sin(_pulseCtrl.value * math.pi))
                                : 0.32;
                            return IgnorePointer(
                              child: Container(
                                width: 66,
                                height: 66,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  gradient: RadialGradient(
                                    colors: [
                                      widget.glowColor!.withValues(alpha: pulse),
                                      widget.glowColor!.withValues(alpha: 0.0),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      widget.child,
                      if (widget.badgeText != null)
                        Positioned(
                          top: -8,
                          right: -8,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: SproutGameColors.botanicalAmber,
                              borderRadius:
                                  BorderRadius.circular(QingyaRadius.pill),
                              border: Border.all(
                                color: SproutGameColors.parchmentElevated,
                                width: 1.2,
                              ),
                              boxShadow: const [
                                BoxShadow(
                                  color: Color(0x45000000),
                                  blurRadius: 6,
                                  offset: Offset(0, 2),
                                ),
                              ],
                            ),
                            child: Text(
                              widget.badgeText!,
                              style: const TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w700,
                                color: Colors.white,
                                height: 1.1,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                  if (widget.label != null) ...[
                    const SizedBox(height: 2),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2.5,
                      ),
                      decoration: BoxDecoration(
                        color: widget.highlighted
                            ? SproutGameColors.botanicalAmber
                            : SproutGameColors.parchmentElevated
                                .withValues(alpha: 0.92),
                        borderRadius: BorderRadius.circular(QingyaRadius.pill),
                        border: Border.all(
                          color: widget.highlighted
                              ? SproutGameColors.brassHighlight
                              : SproutGameColors.woodFrame.withValues(alpha: 0.55),
                          width: 0.9,
                        ),
                        boxShadow: const [
                          BoxShadow(
                            color: Color(0x2E24160C),
                            blurRadius: 5,
                            offset: Offset(0, 2),
                          ),
                        ],
                      ),
                      child: Text(
                        widget.label!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: widget.highlighted
                              ? Colors.white
                              : SproutGameColors.inkPrimary,
                          height: 1.1,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
          ),
        ),
      ),
    );
  }
}

/// 温室圆角黄铜小图标徽章按钮（用于返回、刷新等轻量辅助操作）。
class SproutBrassIconButton extends StatelessWidget {
  const SproutBrassIconButton({
    super.key,
    required this.icon,
    required this.tooltip,
    this.loading = false,
    this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final bool loading;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: loading ? null : onTap,
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
          child: Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: SproutGameColors.parchmentElevated.withValues(alpha: 0.92),
              border: Border.all(
                color: SproutGameColors.woodFrame.withValues(alpha: 0.72),
                width: 1.4,
              ),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x3820140A),
                  blurRadius: 8,
                  offset: Offset(0, 3),
                ),
              ],
            ),
            alignment: Alignment.center,
            child: loading
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: SproutGameColors.woodFrame,
                    ),
                  )
                : Icon(
                    icon,
                    size: 18,
                    color: SproutGameColors.inkPrimary,
                  ),
          ),
        ),
      ),
    );
  }
}

/// 温室手账全游戏化弹出书页容器：
/// - 桌面宽屏（>= 760px）：以双页皮革植物图鉴书（ui_journal_spread.png）展开呈现
/// - 手机窄屏（< 760px）：以竖版木框羊皮纸单页（ui_parchment_panel.png）精致呈现
/// - 自动注入暖羊皮纸可可墨水主题，确保深色模式下文字对比度依然清晰自然
class SproutGameBookOverlay extends StatelessWidget {
  const SproutGameBookOverlay({
    super.key,
    required this.title,
    required this.propIcon,
    required this.onClose,
    required this.child,
    this.subtitle,
    this.maxWidth = 1080,
    this.preferVerticalPanel = false,
  });

  final String title;
  final SproutPropKind propIcon;
  final String? subtitle;
  final VoidCallback onClose;
  final Widget child;
  final double maxWidth;
  final bool preferVerticalPanel;

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final safePad = MediaQuery.paddingOf(context);
    final availW = math.max(296.0, size.width - safePad.horizontal);
    final availH = math.max(380.0, size.height - safePad.vertical);
    final useBookSpread = !preferVerticalPanel && size.width >= 760;
    final reduced = QingyaMotion.isReduced(context);
    final targetW = useBookSpread
        ? math.min(availW - 36, maxWidth)
        : math.min(availW - 20, preferVerticalPanel ? 520.0 : 540.0);
    final targetH = useBookSpread
        ? math.min(availH - 40, 740.0)
        : math.min(availH - 24, 780.0);

    final innerPad = useBookSpread
        ? EdgeInsets.fromLTRB(
            (targetW * 0.062).clamp(32.0, 68.0),
            (targetH * 0.062).clamp(26.0, 46.0),
            (targetW * 0.062).clamp(32.0, 68.0),
            (targetH * 0.072).clamp(28.0, 52.0),
          )
        : const EdgeInsets.fromLTRB(16, 16, 16, 16);

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): onClose,
      },
      child: Focus(
        autofocus: true,
        child: Stack(
          fit: StackFit.expand,
          children: [
            // 暖暮暗角半透明遮罩（背后仍可见鲜活的玻璃花房）
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onClose,
              child: reduced
                  ? const ColoredBox(color: Color(0xA61D140D))
                  : BackdropFilter(
                      filter: ImageFilter.blur(sigmaX: 4, sigmaY: 4),
                      child: const ColoredBox(color: Color(0x961D140D)),
                    ),
            ),
            Center(
              child: SizedBox(
                width: targetW,
                height: targetH,
                child: Theme(
                  data: sproutParchmentTheme(),
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      // 宽屏使用双页手绘皮革书；手机竖屏改用无变形胡桃木镶黄铜精装羊皮纸底板
                      Positioned.fill(
                        child: useBookSpread
                            ? Image.asset(
                                SproutGameUiSkin.journalSpread.assetPath,
                                fit: BoxFit.fill,
                                filterQuality: FilterQuality.medium,
                                errorBuilder: (_, __, ___) => DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: SproutGameColors.parchment,
                                    borderRadius: BorderRadius.circular(20),
                                    border: Border.all(
                                      color: SproutGameColors.woodFrame,
                                      width: 4,
                                    ),
                                  ),
                                ),
                              )
                            : Container(
                                padding: const EdgeInsets.all(5),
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
                                    width: 1.8,
                                  ),
                                ),
                                child: Container(
                                  decoration: BoxDecoration(
                                    color: SproutGameColors.parchment,
                                    borderRadius: BorderRadius.circular(15),
                                  ),
                                ),
                              ),
                      ),
                      // 书页内容区（严格避开皮革边与四角花纹）
                      Positioned.fill(
                        child: Padding(
                          padding: innerPad,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Row(
                                children: [
                                  QingyaPropArt(prop: propIcon, size: 24),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 16,
                                            fontWeight: FontWeight.w700,
                                            color: SproutGameColors.inkPrimary,
                                            height: 1.15,
                                          ),
                                        ),
                                        if (subtitle != null)
                                          Text(
                                            subtitle!,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontSize: 11.5,
                                              color:
                                                  SproutGameColors.inkSecondary,
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Tooltip(
                                    message: '合上手账',
                                    child: Material(
                                      color: Colors.transparent,
                                      child: InkWell(
                                        onTap: onClose,
                                        borderRadius: BorderRadius.circular(
                                          QingyaRadius.pill,
                                        ),
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 10,
                                            vertical: 5,
                                          ),
                                          decoration: BoxDecoration(
                                            color: SproutGameColors.waxSealRed
                                                .withValues(alpha: 0.12),
                                            borderRadius: BorderRadius.circular(
                                              QingyaRadius.pill,
                                            ),
                                            border: Border.all(
                                              color: SproutGameColors.waxSealRed
                                                  .withValues(alpha: 0.36),
                                            ),
                                          ),
                                          child: const Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(
                                                Icons.close_rounded,
                                                size: 14,
                                                color:
                                                    SproutGameColors.waxSealRed,
                                              ),
                                              SizedBox(width: 3),
                                              Text(
                                                '返回温室',
                                                style: TextStyle(
                                                  fontSize: 11.5,
                                                  fontWeight: FontWeight.w600,
                                                  color: SproutGameColors
                                                      .waxSealRed,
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
                              const SizedBox(height: 8),
                              Divider(
                                height: 1,
                                color: SproutGameColors.woodFrame
                                    .withValues(alpha: 0.24),
                              ),
                              const SizedBox(height: 10),
                              Expanded(
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(10),
                                  child: child,
                                ),
                              ),
                            ],
                          ),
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
    );
  }
}
