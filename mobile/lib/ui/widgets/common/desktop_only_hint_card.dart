import 'package:flutter/material.dart';

import '../../../theme/qingya_theme.dart';

/// 手机端复杂编辑区域的通用克制中性提示条（MCP 网关与技能管理共用，避免强提醒色抢占视觉重心）。
class QingyaDesktopOnlyHintCard extends StatelessWidget {
  const QingyaDesktopOnlyHintCard({
    super.key,
    this.title = '请在轻芽桌面端进行编辑配置',
    this.message = '',
    this.icon = Icons.laptop_mac_rounded,
    this.compact = false,
  });

  /// 提示主标题。
  final String title;

  /// 可选补充说明文案；为空时不渲染副文案行。
  final String message;

  /// 左侧语义图标，默认使用桌面端图标。
  final IconData icon;

  /// 是否使用更紧凑的内边距与字号。
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 12 : 14,
        vertical: compact ? 9 : 11,
      ),
      decoration: BoxDecoration(
        color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.65 : 0.85),
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(color: c.hairline, width: 0.85),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              icon,
              size: compact ? 15 : 16,
              color: c.textSecondary,
            ),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: compact ? 12 : 12.5,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
                if (message.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    message,
                    style: TextStyle(
                      fontSize: 11.5,
                      height: 1.4,
                      color: c.textTertiary,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}
