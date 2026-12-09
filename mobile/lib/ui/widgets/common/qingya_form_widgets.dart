import 'package:flutter/material.dart';

import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../mcp/mcp_common_widgets.dart';
import 'glass_surface.dart';

/// 轻芽全站统一的弹窗/自适应面板骨架：
/// - 顶栏：标题 + 可选副标题 + 可选右侧扩展控件 + 紧凑关闭按钮 + 1px 分隔线
/// - 主体：默认可滚动内边距（也可设 `scrollable: false` 由子组件自行接管列表）+ 内联错误横幅
/// - 底栏：可选左侧辅助区（如启用开关、计数摘要）+ 取消文本按钮 + `McpSoftActionButton` 主按钮
class QingyaModalScaffold extends StatelessWidget {
  const QingyaModalScaffold({
    super.key,
    required this.title,
    required this.child,
    this.subtitle,
    this.headerTrailing,
    this.errorText,
    this.scrollable = true,
    this.bodyPadding = const EdgeInsets.fromLTRB(22, 16, 22, 18),
    this.showFooter = true,
    this.footerLeading,
    this.cancelLabel = '取消',
    this.onCancel,
    this.confirmLabel,
    this.confirmIcon,
    this.onConfirm,
    this.confirmPrimary = true,
    this.confirmDanger = false,
    this.confirmLoading = false,
    this.extraActions = const [],
  });

  final String title;
  final String? subtitle;
  final Widget? headerTrailing;
  final Widget child;
  final String? errorText;
  final bool scrollable;
  final EdgeInsetsGeometry bodyPadding;
  final bool showFooter;
  final Widget? footerLeading;
  final String? cancelLabel;
  final VoidCallback? onCancel;
  final String? confirmLabel;
  final IconData? confirmIcon;
  final VoidCallback? onConfirm;
  final bool confirmPrimary;
  final bool confirmDanger;
  final bool confirmLoading;
  final List<Widget> extraActions;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final hasError = errorText != null && errorText!.trim().isNotEmpty;

    Widget errorBanner() => Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          decoration: BoxDecoration(
            color: c.confirmSoft,
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
          ),
          child: Row(
            children: [
              Icon(Icons.error_outline_rounded, size: 15, color: c.confirm),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  errorText!.trim(),
                  style: TextStyle(
                    fontSize: 12,
                    color: c.confirm,
                    height: 1.35,
                  ),
                ),
              ),
            ],
          ),
        );

    final Widget bodyContent;
    if (scrollable) {
      bodyContent = SingleChildScrollView(
        padding: bodyPadding,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            child,
            if (hasError) ...[
              const SizedBox(height: 14),
              errorBanner(),
            ],
          ],
        ),
      );
    } else {
      bodyContent = Padding(
        padding: bodyPadding,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(child: child),
            if (hasError) ...[
              const SizedBox(height: 12),
              errorBanner(),
            ],
          ],
        ),
      );
    }

    return Material(
      type: MaterialType.transparency,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(22, 16, 14, 13),
            child: Row(
              crossAxisAlignment: subtitle != null && subtitle!.isNotEmpty
                  ? CrossAxisAlignment.start
                  : CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          color: c.textPrimary,
                          letterSpacing: -0.2,
                        ),
                      ),
                      if (subtitle != null && subtitle!.trim().isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          subtitle!.trim(),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: c.textTertiary,
                            height: 1.35,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (headerTrailing != null) ...[
                  const SizedBox(width: 8),
                  headerTrailing!,
                ],
                const SizedBox(width: 4),
                IconButton(
                  tooltip: '关闭',
                  visualDensity: VisualDensity.compact,
                  onPressed: onCancel ?? () => Navigator.of(context).pop(),
                  icon: Icon(
                    Icons.close_rounded,
                    size: 19,
                    color: c.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: c.divider),
          Flexible(child: bodyContent),
          if (showFooter) ...[
            Divider(height: 1, color: c.divider),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 11, 20, 14),
              child: Row(
                children: [
                  if (footerLeading != null)
                    Expanded(child: footerLeading!)
                  else
                    const Spacer(),
                  if (cancelLabel != null && cancelLabel!.isNotEmpty)
                    TextButton(
                      onPressed: confirmLoading
                          ? null
                          : (onCancel ?? () => Navigator.of(context).pop()),
                      style: TextButton.styleFrom(
                        foregroundColor: c.textSecondary,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                      ),
                      child: Text(cancelLabel!),
                    ),
                  for (final action in extraActions) ...[
                    const SizedBox(width: 8),
                    action,
                  ],
                  if (confirmLabel != null && confirmLabel!.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    McpSoftActionButton(
                      label: confirmLabel!,
                      icon: confirmIcon,
                      primary: confirmPrimary && !confirmDanger,
                      danger: confirmDanger,
                      loading: confirmLoading,
                      onTap: onConfirm,
                    ),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 静态顶标签 + 通透凹陷输入槽（告别切框悬浮标签，支持右侧内联按钮如「浏览…」）。
class QingyaFormField extends StatelessWidget {
  const QingyaFormField({
    super.key,
    required this.label,
    required this.controller,
    this.trailingHint,
    this.labelTrailing,
    this.trailingButton,
    this.hintText,
    this.monospace = false,
    this.enabled = true,
    this.obscureText = false,
    this.autofocus = false,
    this.maxLines = 1,
    this.minLines,
    this.keyboardType,
    this.onChanged,
    this.onSubmitted,
  });

  final String label;
  final TextEditingController controller;
  final String? trailingHint;
  final Widget? labelTrailing;
  final Widget? trailingButton;
  final String? hintText;
  final bool monospace;
  final bool enabled;
  final bool obscureText;
  final bool autofocus;
  final int? maxLines;
  final int? minLines;
  final TextInputType? keyboardType;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final textStyle = monospace
        ? qingyaMonoStyle(
            size: 12.5,
            color: enabled ? c.textPrimary : c.textTertiary,
            tabular: false,
          )
        : TextStyle(
            fontSize: 13,
            color: enabled ? c.textPrimary : c.textTertiary,
          );

    final hasCjkHint =
        hintText != null && RegExp(r'[^\x00-\x7F]').hasMatch(hintText!);
    final hintStyle = (monospace && !hasCjkHint)
        ? qingyaMonoStyle(
            size: 12,
            color: c.textTertiary.withValues(alpha: 0.72),
            tabular: false,
          )
        : TextStyle(
            fontSize: 12.5,
            color: c.textTertiary.withValues(alpha: 0.75),
          );

    final textField = TextField(
      controller: controller,
      enabled: enabled,
      obscureText: obscureText,
      autofocus: autofocus,
      maxLines: obscureText ? 1 : maxLines,
      minLines: obscureText ? 1 : minLines,
      keyboardType: keyboardType,
      onChanged: onChanged,
      onSubmitted: onSubmitted,
      style: textStyle,
      decoration: InputDecoration(
        isDense: true,
        filled: true,
        fillColor: enabled
            ? (c.isDark ? c.scaffold : c.scaffold.withValues(alpha: 0.72))
            : c.surfaceSubtle.withValues(alpha: 0.55),
        hintText: hintText,
        hintStyle: hintStyle,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 11,
          vertical: 10,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          borderSide: BorderSide(
            color: c.hairline.withValues(alpha: c.isDark ? 0.85 : 0.9),
            width: 0.85,
          ),
        ),
        disabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          borderSide: BorderSide(
            color: c.hairline.withValues(alpha: 0.45),
            width: 0.8,
          ),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          borderSide: BorderSide(
            color: c.primary.withValues(alpha: 0.78),
            width: 1.25,
          ),
        ),
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (label.isNotEmpty ||
            (trailingHint != null && trailingHint!.isNotEmpty) ||
            labelTrailing != null) ...[
          Row(
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: c.textSecondary,
                ),
              ),
              if (trailingHint != null && trailingHint!.isNotEmpty) ...[
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    trailingHint!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.right,
                    style: TextStyle(fontSize: 11, color: c.textTertiary),
                  ),
                ),
              ] else if (labelTrailing != null) ...[
                const Spacer(),
              ],
              if (labelTrailing != null) ...[
                const SizedBox(width: 6),
                labelTrailing!,
              ],
            ],
          ),
          const SizedBox(height: 6),
        ],
        if (trailingButton == null)
          textField
        else
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(child: textField),
              const SizedBox(width: 8),
              trailingButton!,
            ],
          ),
      ],
    );
  }
}

/// 轻盈单选胶囊组（取代笨重的原生下拉表单框）。
class QingyaOptionPills<T> extends StatelessWidget {
  const QingyaOptionPills({
    super.key,
    this.label = '',
    required this.value,
    required this.options,
    required this.onChanged,
  });

  final String label;
  final T value;
  final List<(T, String)> options;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final pills = Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final (optVal, optLabel) in options)
          QingyaTapScale(
            onTap: () => onChanged(optVal),
            pressedScale: 0.96,
            child: InkWell(
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              onTap: () => onChanged(optVal),
              child: AnimatedContainer(
                duration: QingyaMotion.duration(context, QingyaMotion.fast),
                curve: QingyaMotion.enterCurve,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6.5,
                ),
                decoration: BoxDecoration(
                  color: optVal == value
                      ? (c.isDark ? c.card : c.textPrimary)
                      : (c.isDark
                          ? c.scaffold
                          : c.surfaceSubtle.withValues(alpha: 0.85)),
                  borderRadius: BorderRadius.circular(QingyaRadius.sm),
                  border: Border.all(
                    color: optVal == value
                        ? (c.isDark
                            ? c.primary.withValues(alpha: 0.65)
                            : c.textPrimary)
                        : c.hairline.withValues(alpha: 0.6),
                    width: 0.85,
                  ),
                ),
                child: Text(
                  optLabel,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight:
                        optVal == value ? FontWeight.w600 : FontWeight.w500,
                    color: optVal == value
                        ? (c.isDark ? c.textPrimary : c.card)
                        : c.textSecondary,
                    height: 1.1,
                  ),
                ),
              ),
            ),
          ),
      ],
    );

    if (label.isEmpty) return pills;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w500,
            color: c.textSecondary,
          ),
        ),
        const SizedBox(height: 7),
        pills,
      ],
    );
  }
}

/// 键值对输入控制器组。
class QingyaKvEntryControllers {
  QingyaKvEntryControllers({String key = '', String value = ''})
      : keyCtrl = TextEditingController(text: key),
        valueCtrl = TextEditingController(text: value);

  final TextEditingController keyCtrl;
  final TextEditingController valueCtrl;

  void dispose() {
    keyCtrl.dispose();
    valueCtrl.dispose();
  }
}

/// 简洁结构化键值对行编辑器（请求头 / 环境变量）：空态极轻，按需逐行增删。
class QingyaKvRowsEditor extends StatelessWidget {
  const QingyaKvRowsEditor({
    super.key,
    required this.label,
    required this.hint,
    required this.keyHint,
    required this.valueHint,
    required this.rows,
    required this.onAdd,
    required this.onRemove,
  });

  final String label;
  final String hint;
  final String keyHint;
  final String valueHint;
  final List<QingyaKvEntryControllers> rows;
  final VoidCallback onAdd;
  final ValueChanged<int> onRemove;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    InputDecoration cellDecoration(String placeholder) => InputDecoration(
          isDense: true,
          filled: true,
          fillColor:
              c.isDark ? c.scaffold : c.scaffold.withValues(alpha: 0.72),
          hintText: placeholder,
          hintStyle: qingyaMonoStyle(
            size: 11.5,
            color: c.textTertiary.withValues(alpha: 0.7),
            tabular: false,
          ),
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
            borderSide: BorderSide(
              color: c.hairline.withValues(alpha: 0.85),
              width: 0.85,
            ),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
            borderSide: BorderSide(
              color: c.primary.withValues(alpha: 0.78),
              width: 1.25,
            ),
          ),
        );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: c.textSecondary,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                hint,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: c.textTertiary),
              ),
            ),
            QingyaInlineGhostPill(
              label: '添加',
              icon: Icons.add_rounded,
              onTap: onAdd,
            ),
          ],
        ),
        if (rows.isNotEmpty) ...[
          const SizedBox(height: 8),
          for (var i = 0; i < rows.length; i++) ...[
            if (i > 0) const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  flex: 4,
                  child: TextField(
                    controller: rows[i].keyCtrl,
                    style: qingyaMonoStyle(
                      size: 12,
                      color: c.textPrimary,
                      tabular: false,
                    ),
                    decoration: cellDecoration(keyHint),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 6,
                  child: TextField(
                    controller: rows[i].valueCtrl,
                    style: qingyaMonoStyle(
                      size: 12,
                      color: c.textPrimary,
                      tabular: false,
                    ),
                    decoration: cellDecoration(valueHint),
                  ),
                ),
                const SizedBox(width: 4),
                IconButton(
                  tooltip: '移除',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  onPressed: () => onRemove(i),
                  icon: Icon(
                    Icons.close_rounded,
                    size: 15,
                    color: c.textTertiary,
                  ),
                ),
              ],
            ),
          ],
        ],
      ],
    );
  }
}

/// 轻量内联幽灵胶囊按钮（如「浏览…」「复制」「添加」「剪贴板识别」）。
class QingyaInlineGhostPill extends StatelessWidget {
  const QingyaInlineGhostPill({
    super.key,
    required this.label,
    required this.onTap,
    this.icon,
    this.accent,
  });

  final String label;
  final VoidCallback? onTap;
  final IconData? icon;
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final fg = accent ?? c.textSecondary;
    return QingyaTapScale(
      onTap: onTap,
      pressedScale: 0.96,
      child: Material(
        color: c.isDark
            ? c.card.withValues(alpha: 0.75)
            : c.card.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(QingyaRadius.xs + 2),
        child: InkWell(
          borderRadius: BorderRadius.circular(QingyaRadius.xs + 2),
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4.5),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(QingyaRadius.xs + 2),
              border: Border.all(
                color: c.hairline.withValues(alpha: 0.8),
                width: 0.8,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (icon != null) ...[
                  Icon(icon, size: 13, color: fg),
                  const SizedBox(width: 3),
                ],
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                    color: fg,
                    height: 1.1,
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

/// 轻盈无噪点开关行（取代厚重的原生 SwitchListTile）。
class QingyaSwitchRow extends StatelessWidget {
  const QingyaSwitchRow({
    super.key,
    required this.title,
    required this.value,
    required this.onChanged,
    this.subtitle,
    this.enclosed = true,
    this.compact = false,
  });

  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final bool enclosed;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final row = Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: compact ? 12.5 : 13,
                  fontWeight: FontWeight.w500,
                  color: c.textPrimary,
                ),
              ),
              if (subtitle != null && subtitle!.trim().isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  subtitle!.trim(),
                  style: TextStyle(
                    fontSize: 11.5,
                    color: c.textTertiary,
                    height: 1.3,
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(width: 10),
        SizedBox(
          height: 28,
          child: Transform.scale(
            scale: 0.82,
            alignment: Alignment.centerRight,
            child: Switch.adaptive(
              value: value,
              onChanged: onChanged,
            ),
          ),
        ),
      ],
    );

    if (!enclosed) return row;

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: 12,
        vertical: compact ? 8 : 10,
      ),
      decoration: BoxDecoration(
        color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.45 : 0.65),
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        border: Border.all(color: c.hairline.withValues(alpha: 0.7), width: 0.8),
      ),
      child: row,
    );
  }
}

/// 渐进折叠区块（用于统一承接表单中的「高级选项」）。
class QingyaFormAdvancedSection extends StatelessWidget {
  const QingyaFormAdvancedSection({
    super.key,
    required this.title,
    required this.expanded,
    required this.onToggle,
    required this.child,
    this.summary = '',
  });

  final String title;
  final String summary;
  final bool expanded;
  final VoidCallback onToggle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        InkWell(
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          onTap: onToggle,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Row(
              children: [
                Icon(
                  expanded
                      ? Icons.keyboard_arrow_down_rounded
                      : Icons.keyboard_arrow_right_rounded,
                  size: 17,
                  color: c.textSecondary,
                ),
                const SizedBox(width: 4),
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: c.textSecondary,
                  ),
                ),
                if (!expanded && summary.trim().isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      summary.trim(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        if (expanded) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.38 : 0.55),
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              border: Border.all(
                color: c.hairline.withValues(alpha: 0.7),
                width: 0.8,
              ),
            ),
            child: child,
          ),
        ],
      ],
    );
  }
}
