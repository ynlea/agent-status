import 'package:flutter/material.dart';

import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';

/// 轻盈克制空状态（柔和无框圆图标 + 简洁短文案 + 可选主操作）。
class EmptyState extends StatelessWidget {
  const EmptyState({
    super.key,
    this.icon,
    required this.title,
    this.subtitle,
    this.action,
    this.compact = false,
  });

  final IconData? icon;
  final String title;
  final String? subtitle;
  final Widget? action;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final boxSize = compact ? 42.0 : 52.0;
    final iconSize = compact ? 20.0 : 24.0;

    return QingyaEntrance(
      offsetY: 5.0,
      duration: QingyaMotion.standard,
      child: Center(
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 16 : 24,
            vertical: compact ? 22 : 36,
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 380),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: boxSize,
                  height: boxSize,
                  decoration: BoxDecoration(
                    color: c.surfaceSubtle,
                    shape: BoxShape.circle,
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    icon ?? Icons.inbox_outlined,
                    size: iconSize,
                    color: c.textTertiary,
                  ),
                ),
                SizedBox(height: compact ? 10 : 14),
                Text(
                  title,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: compact ? 13.5 : 15,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
                if (subtitle != null && subtitle!.isNotEmpty) ...[
                  const SizedBox(height: 5),
                  Text(
                    subtitle!,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: c.textTertiary,
                      height: 1.45,
                    ),
                  ),
                ],
                if (action != null) ...[
                  const SizedBox(height: 16),
                  action!,
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
