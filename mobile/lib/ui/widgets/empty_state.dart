import 'package:flutter/material.dart';

import '../../theme/qingya_theme.dart';

/// 极简控制台风格空状态（全面去插画化，使用线性图标框与可选操作/命令引导）。
class EmptyState extends StatelessWidget {
  const EmptyState({
    super.key,
    this.asset = '',
    this.icon,
    required this.title,
    this.subtitle,
    this.action,
    this.compact = false,
  });

  /// 兼容历史调用参数；若未显式传入 `icon`，会根据语义关键词自动匹配线性图标。
  final String asset;
  final IconData? icon;
  final String title;
  final String? subtitle;
  final Widget? action;
  final bool compact;

  IconData _resolveIcon() {
    if (icon != null) return icon!;
    final hint = '$asset $title'.toLowerCase();
    if (hint.contains('error') || hint.contains('失败')) {
      return Icons.error_outline_rounded;
    }
    if (hint.contains('search') || hint.contains('匹配')) {
      return Icons.search_off_rounded;
    }
    if (hint.contains('device') || hint.contains('设备')) {
      return Icons.dns_outlined;
    }
    if (hint.contains('offline') || hint.contains('离线')) {
      return Icons.cloud_off_rounded;
    }
    return Icons.inbox_outlined;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final boxSize = compact ? 38.0 : 44.0;
    final iconSize = compact ? 18.0 : 21.0;

    return Center(
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: compact ? 14 : 24,
          vertical: compact ? 16 : 28,
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: boxSize,
                height: boxSize,
                decoration: BoxDecoration(
                  color: c.surfaceSubtle,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: c.border),
                ),
                alignment: Alignment.center,
                child: Icon(
                  _resolveIcon(),
                  size: iconSize,
                  color: c.textTertiary,
                ),
              ),
              SizedBox(height: compact ? 8 : 12),
              Text(
                title,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: compact ? 13 : 14.5,
                  fontWeight: FontWeight.w700,
                  color: c.textPrimary,
                ),
              ),
              if (subtitle != null && subtitle!.isNotEmpty) ...[
                const SizedBox(height: 5),
                Text(
                  subtitle!,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12,
                    color: c.textSecondary,
                    height: 1.45,
                  ),
                ),
              ],
              if (action != null) ...[
                const SizedBox(height: 14),
                action!,
              ],
            ],
          ),
        ),
      ),
    );
  }
}
