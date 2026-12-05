import 'package:flutter/material.dart';

import '../../theme/qingya_theme.dart';

/// 柔和分组卡片容器（用于设置页等分组表单）。
class QingyaGroupCard extends StatelessWidget {
  const QingyaGroupCard({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(color: c.hairline),
        boxShadow: c.cardShadow,
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }
}

/// 分组小标题（克制留白与中等字重）。
class QingyaSectionCaption extends StatelessWidget {
  const QingyaSectionCaption(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Padding(
      padding: const EdgeInsets.only(left: 6, bottom: 8),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12,
          color: c.textTertiary,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.2,
        ),
      ),
    );
  }
}
