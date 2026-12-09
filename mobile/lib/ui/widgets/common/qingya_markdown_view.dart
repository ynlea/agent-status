import 'package:flutter/material.dart';
import 'package:flutter_markdown/flutter_markdown.dart';

import '../../../theme/qingya_theme.dart';
import 'dashboard_card.dart';

/// 基于轻芽深浅双色板与等宽字体构建统一的 Markdown 排版样式表。
MarkdownStyleSheet buildQingyaMarkdownStyleSheet(
  QingyaPalette c, {
  bool compact = false,
}) {
  return MarkdownStyleSheet(
    p: TextStyle(
      fontSize: compact ? 13 : 14,
      height: compact ? 1.55 : 1.6,
      color: c.textPrimary,
    ),
    h1: TextStyle(
      fontSize: compact ? 16 : 18,
      fontWeight: FontWeight.w600,
      color: c.textPrimary,
    ),
    h2: TextStyle(
      fontSize: compact ? 14.5 : 16,
      fontWeight: FontWeight.w600,
      color: c.textPrimary,
    ),
    h3: TextStyle(
      fontSize: compact ? 13.5 : 14.5,
      fontWeight: FontWeight.w600,
      color: c.textPrimary,
    ),
    h4: TextStyle(
      fontSize: compact ? 13 : 14,
      fontWeight: FontWeight.w600,
      color: c.textPrimary,
    ),
    strong: TextStyle(
      fontWeight: FontWeight.w600,
      color: c.textPrimary,
    ),
    em: TextStyle(
      fontStyle: FontStyle.italic,
      color: c.textPrimary,
    ),
    code: qingyaMonoStyle(
      size: compact ? 12 : 12.5,
      color: c.primaryDark,
      tabular: false,
    ).copyWith(backgroundColor: c.primarySoft),
    codeblockDecoration: BoxDecoration(
      color: c.surfaceSubtle,
      borderRadius: BorderRadius.circular(QingyaRadius.sm),
    ),
    codeblockPadding: EdgeInsets.all(compact ? 10 : 14),
    blockquote: TextStyle(
      fontSize: compact ? 12.5 : 13.5,
      height: compact ? 1.5 : 1.55,
      color: c.textSecondary,
    ),
    blockquoteDecoration: BoxDecoration(
      border: Border(
        left: BorderSide(
          color: c.primary,
          width: 3,
        ),
      ),
    ),
    blockquotePadding: EdgeInsets.fromLTRB(compact ? 10 : 12, 4, 0, 4),
    listBullet: TextStyle(
      fontSize: compact ? 13 : 14,
      color: c.textPrimary,
    ),
    tableHead: TextStyle(
      fontSize: compact ? 12 : 12.5,
      fontWeight: FontWeight.w600,
      color: c.textPrimary,
    ),
    tableBody: TextStyle(
      fontSize: compact ? 12 : 12.5,
      color: c.textSecondary,
    ),
    tableBorder: TableBorder.all(color: c.divider, width: 0.8),
    tableCellsPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    a: TextStyle(
      color: c.primary,
      decoration: TextDecoration.underline,
    ),
    horizontalRuleDecoration: BoxDecoration(
      border: Border(
        top: BorderSide(color: c.divider, width: 1),
      ),
    ),
  );
}

/// 轻芽统一 Markdown 渲染组件（会话输出与 `SKILL.md` 预览共用）：
/// - 内置深浅双主题排版样式与可选文本复制
/// - 支持内置或外部受控的「预览 / 源码」切换模式，方便审查原始 Markdown 与 Frontmatter
class QingyaMarkdownView extends StatefulWidget {
  const QingyaMarkdownView({
    super.key,
    required this.data,
    this.selectable = true,
    this.softLineBreak = true,
    this.compact = false,
    this.showSourceToggle = false,
    this.showSource = false,
    this.onSourceModeChanged,
    this.onTapLink,
    this.emptyPlaceholder,
    this.previewLabel = '预览',
    this.sourceLabel = '源码',
    this.headerLeading,
  });

  /// 待渲染的 Markdown 原文。
  final String data;

  /// 是否允许用户划选复制文本。
  final bool selectable;

  /// 是否将单个换行视为软换行。
  final bool softLineBreak;

  /// 是否使用更紧凑的字号与内边距（适合弹窗或摘要区）。
  final bool compact;

  /// 是否在顶部展示「预览 / 源码」分段切换条。
  final bool showSourceToggle;

  /// 初始或受控的源码展示状态（当 [showSourceToggle] 为 false 时直接生效）。
  final bool showSource;

  /// 切换「预览 / 源码」模式时的回调。
  final ValueChanged<bool>? onSourceModeChanged;

  /// 点击 Markdown 链接时的回调。
  final MarkdownTapLinkCallback? onTapLink;

  /// 当 [data] 为空白字符串时展示的占位文案；为空则正常渲染空文档。
  final String? emptyPlaceholder;

  /// 预览切换标签文案。
  final String previewLabel;

  /// 源码切换标签文案。
  final String sourceLabel;

  /// 展示源码切换条时，左侧可选自定义标识组件。
  final Widget? headerLeading;

  @override
  State<QingyaMarkdownView> createState() => _QingyaMarkdownViewState();
}

class _QingyaMarkdownViewState extends State<QingyaMarkdownView> {
  late bool _showSource = widget.showSource;

  @override
  void didUpdateWidget(covariant QingyaMarkdownView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.showSource != widget.showSource) {
      _showSource = widget.showSource;
    }
  }

  void _setSourceMode(bool next) {
    if (_showSource == next) return;
    setState(() => _showSource = next);
    widget.onSourceModeChanged?.call(next);
  }

  Widget _buildRawSource(QingyaPalette c) {
    final style = qingyaMonoStyle(
      size: widget.compact ? 12 : 12.5,
      color: c.textPrimary,
      height: 1.55,
      tabular: false,
    );
    return Container(
      width: double.infinity,
      padding: EdgeInsets.all(widget.compact ? 10 : 14),
      decoration: BoxDecoration(
        color: c.surfaceSubtle,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        border: Border.all(color: c.hairline, width: 0.85),
      ),
      child: widget.selectable
          ? SelectableText(widget.data, style: style)
          : Text(widget.data, style: style),
    );
  }

  Widget _buildRenderedMarkdown(QingyaPalette c) {
    return MarkdownBody(
      data: widget.data,
      selectable: widget.selectable,
      softLineBreak: widget.softLineBreak,
      onTapLink: widget.onTapLink,
      styleSheet: buildQingyaMarkdownStyleSheet(c, compact: widget.compact),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    if (widget.data.trim().isEmpty && widget.emptyPlaceholder != null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 20),
        child: Center(
          child: Text(
            widget.emptyPlaceholder!,
            style: TextStyle(
              fontSize: 13,
              color: c.textTertiary,
            ),
          ),
        ),
      );
    }

    final body =
        _showSource ? _buildRawSource(c) : _buildRenderedMarkdown(c);

    if (!widget.showSourceToggle) {
      return body;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            if (widget.headerLeading != null)
              Expanded(child: widget.headerLeading!)
            else
              const Spacer(),
            SegmentedToggle<bool>(
              compact: true,
              value: _showSource,
              options: [
                (false, widget.previewLabel),
                (true, widget.sourceLabel),
              ],
              onChanged: _setSourceMode,
            ),
          ],
        ),
        const SizedBox(height: 10),
        body,
      ],
    );
  }
}
