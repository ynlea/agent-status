import 'package:flutter/material.dart';

import '../../../theme/qingya_theme.dart';

/// 通用设备切换器与设备胶囊条的数据项模型（MCP 网关与技能管理共用）。
@immutable
class QingyaHeaderDeviceItem {
  const QingyaHeaderDeviceItem({
    required this.id,
    required this.name,
    this.subtitle = '',
    this.suffix = '',
    this.online = true,
    this.statusColor,
    this.hasBadge = false,
    this.badgeColor,
  });

  /// 设备唯一标识（用于选中态比对与回调传参）。
  final String id;

  /// 设备展示名称。
  final String name;

  /// 下拉菜单中的状态副标题（如「运行中 · 127.0.0.1:19190」、「离线」或「已同步 · 12 技能」）。
  final String subtitle;

  /// 顶栏胶囊触发器右侧的可选等宽后缀（如监听端口 `:19190`，紧凑模式自动隐藏）。
  final String suffix;

  /// 设备是否在线（当 [statusColor] 为空时作为默认圆点颜色回退）。
  final bool online;

  /// 自定义状态圆点颜色；为空时按 [online] 自动取 `c.done` / `c.offline`。
  final Color? statusColor;

  /// 横向设备胶囊条右侧是否显示提示圆点（如存在待同步会话或技能冲突）。
  final bool hasBadge;

  /// 提示圆点颜色；为空时默认取 `c.working`。
  final Color? badgeColor;
}

/// 顶栏右侧通用设备切换器（MCP 网关与技能管理共用，呈现当前设备状态、可选后缀与下拉切换菜单）。
class QingyaHeaderDeviceMenu extends StatelessWidget {
  const QingyaHeaderDeviceMenu({
    super.key,
    required this.items,
    required this.selectedId,
    required this.onSelect,
    this.compact = false,
    this.tooltip = '切换设备',
    this.suffixBuilder,
    this.subtitleBuilder,
    this.statusColorBuilder,
  });

  final List<QingyaHeaderDeviceItem> items;
  final String selectedId;
  final ValueChanged<String> onSelect;
  final bool compact;
  final String tooltip;

  /// 可选覆盖触发器右侧等宽后缀的构建器（未提供时回退至 [QingyaHeaderDeviceItem.suffix]）。
  final String Function(QingyaHeaderDeviceItem item)? suffixBuilder;

  /// 可选覆盖下拉项副标题的构建器（未提供时回退至 [QingyaHeaderDeviceItem.subtitle]）。
  final String Function(QingyaHeaderDeviceItem item)? subtitleBuilder;

  /// 可选覆盖状态圆点颜色的构建器（未提供时优先使用 [QingyaHeaderDeviceItem.statusColor]，再按在线态回退）。
  final Color Function(QingyaPalette c, QingyaHeaderDeviceItem item)?
      statusColorBuilder;

  Color _resolveDotColor(QingyaPalette c, QingyaHeaderDeviceItem item) {
    if (statusColorBuilder != null) return statusColorBuilder!(c, item);
    if (item.statusColor != null) return item.statusColor!;
    return item.online ? c.done : c.offline;
  }

  String _resolveSubtitle(QingyaHeaderDeviceItem item) {
    return (subtitleBuilder?.call(item) ?? item.subtitle).trim();
  }

  String _resolveSuffix(QingyaHeaderDeviceItem item) {
    return (suffixBuilder?.call(item) ?? item.suffix).trim();
  }

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    final c = context.qingya;
    var selected = items.first;
    for (final item in items) {
      if (item.id == selectedId) {
        selected = item;
        break;
      }
    }

    final suffixText = _resolveSuffix(selected);
    final showSuffix = !compact && suffixText.isNotEmpty;

    return PopupMenuButton<String>(
      tooltip: tooltip,
      initialValue: selected.id,
      onSelected: onSelect,
      position: PopupMenuPosition.under,
      itemBuilder: (ctx) => [
        for (final item in items)
          PopupMenuItem<String>(
            value: item.id,
            child: Row(
              children: [
                _DeviceStatusDot(
                  color: _resolveDotColor(c, item),
                  size: 7,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        item.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: item.id == selected.id
                              ? FontWeight.w600
                              : FontWeight.w500,
                        ),
                      ),
                      if (_resolveSubtitle(item).isNotEmpty)
                        Text(
                          _resolveSubtitle(item),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11, color: c.textTertiary),
                        ),
                    ],
                  ),
                ),
                if (item.id == selected.id) ...[
                  const SizedBox(width: 8),
                  Icon(Icons.check_rounded, size: 16, color: c.primary),
                ],
              ],
            ),
          ),
      ],
      child: Container(
        height: 34,
        padding: EdgeInsets.symmetric(horizontal: compact ? 8 : 12),
        decoration: BoxDecoration(
          color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.78 : 0.88),
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
          border: Border.all(
            color: c.hairline.withValues(alpha: 0.9),
            width: 0.9,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _DeviceStatusDot(
              color: _resolveDotColor(c, selected),
              size: compact ? 6.5 : 7,
            ),
            SizedBox(width: compact ? 5 : 7),
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: compact ? 84 : 148),
              child: Text(
                selected.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: compact ? 11.5 : 12.5,
                  fontWeight: FontWeight.w600,
                  color: c.textPrimary,
                  height: 1.1,
                ),
              ),
            ),
            if (showSuffix) ...[
              const SizedBox(width: 4),
              Text(
                suffixText,
                style: qingyaMonoStyle(
                  size: 11.5,
                  color: c.textTertiary,
                ),
              ),
            ],
            SizedBox(width: compact ? 2 : 3),
            Icon(
              Icons.keyboard_arrow_down_rounded,
              size: compact ? 14 : 16,
              color: c.textTertiary,
            ),
          ],
        ),
      ),
    );
  }
}

/// 多设备横向快速切换胶囊条（用于单机覆写、客户端/代理目录等按设备操作视图）。
class QingyaDeviceSelectorStrip extends StatelessWidget {
  const QingyaDeviceSelectorStrip({
    super.key,
    required this.items,
    required this.selectedId,
    required this.onSelect,
    this.statusColorBuilder,
  });

  final List<QingyaHeaderDeviceItem> items;
  final String? selectedId;
  final ValueChanged<String> onSelect;

  /// 可选覆盖状态圆点颜色的构建器（未提供时优先使用 [QingyaHeaderDeviceItem.statusColor]，再按在线态回退）。
  final Color Function(QingyaPalette c, QingyaHeaderDeviceItem item)?
      statusColorBuilder;

  Color _resolveDotColor(QingyaPalette c, QingyaHeaderDeviceItem item) {
    if (statusColorBuilder != null) return statusColorBuilder!(c, item);
    if (item.statusColor != null) return item.statusColor!;
    return item.online ? c.done : c.offline;
  }

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    final c = context.qingya;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) const SizedBox(width: 8),
            _QingyaDeviceChip(
              item: items[i],
              dotColor: _resolveDotColor(c, items[i]),
              selected: items[i].id == selectedId,
              onTap: () => onSelect(items[i].id),
            ),
          ],
        ],
      ),
    );
  }
}

class _QingyaDeviceChip extends StatelessWidget {
  const _QingyaDeviceChip({
    required this.item,
    required this.dotColor,
    required this.selected,
    required this.onTap,
  });

  final QingyaHeaderDeviceItem item;
  final Color dotColor;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Material(
      color: selected ? c.textPrimary : c.card,
      borderRadius: BorderRadius.circular(QingyaRadius.pill),
      child: InkWell(
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(QingyaRadius.pill),
            border: Border.all(
              color: selected ? Colors.transparent : c.hairline,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _DeviceStatusDot(color: dotColor, size: 7),
              const SizedBox(width: 7),
              Text(
                item.name,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: selected ? c.card : c.textPrimary,
                ),
              ),
              if (item.hasBadge) ...[
                const SizedBox(width: 6),
                _DeviceStatusDot(
                  color: item.badgeColor ?? c.working,
                  size: 6,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _DeviceStatusDot extends StatelessWidget {
  const _DeviceStatusDot({
    required this.color,
    this.size = 7,
  });

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    );
  }
}
