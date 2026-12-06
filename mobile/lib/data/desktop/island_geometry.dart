import 'dart:ui';

/// 显示器逻辑几何信息（用于跨屏选屏、绝对锚点与越界钳制，方便无原生环境单测）。
class DisplayGeometry {
  const DisplayGeometry({
    required this.id,
    required this.workArea,
    this.scaleFactor = 1.0,
  });

  final String id;

  /// 扣除任务栏后的可见工作区（支持副屏负坐标）。
  final Rect workArea;

  /// 显示器 DPI 缩放倍率（1.0 = 100%，1.5 = 150%）。
  final double scaleFactor;
}

/// 灵动岛锁定后的固定绝对锚点：
/// 所有展开/收起都严格按此锚点重算，绝不从当前窗口 getBounds 反推，根除向右累积漂移。
class IslandAnchor {
  const IslandAnchor({
    required this.displayId,
    required this.centerX,
    required this.topY,
    required this.workArea,
  });

  final String displayId;
  final double centerX;
  final double topY;
  final Rect workArea;

  @override
  bool operator ==(Object other) {
    return other is IslandAnchor &&
        other.displayId == displayId &&
        other.centerX == centerX &&
        other.topY == topY &&
        other.workArea == workArea;
  }

  @override
  int get hashCode => Object.hash(displayId, centerX, topY, workArea);
}

/// 计算点到矩形的最近欧氏距离平方（点在矩形内返回 0）。
double squaredDistanceToRect(Offset point, Rect rect) {
  final dx = point.dx < rect.left
      ? rect.left - point.dx
      : (point.dx > rect.right ? point.dx - rect.right : 0.0);
  final dy = point.dy < rect.top
      ? rect.top - point.dy
      : (point.dy > rect.bottom ? point.dy - rect.bottom : 0.0);
  return dx * dx + dy * dy;
}

/// 按点位选择命中的显示器：
/// 1. 优先命中精确工作区（避免旧版 visiblePosition + 整屏 size 越界误判相邻屏）
/// 2. 点落在任务栏等工作区外缘时，回退到距离最近的工作区
DisplayGeometry? selectDisplayForPoint(
  List<DisplayGeometry> displays,
  Offset point,
) {
  if (displays.isEmpty) return null;
  for (final d in displays) {
    if (d.workArea.contains(point)) return d;
  }
  DisplayGeometry nearest = displays.first;
  double bestDist = squaredDistanceToRect(point, nearest.workArea);
  for (var i = 1; i < displays.length; i++) {
    final cand = displays[i];
    final dist = squaredDistanceToRect(point, cand.workArea);
    if (dist < bestDist) {
      bestDist = dist;
      nearest = cand;
    }
  }
  return nearest;
}

/// 解析目标显示器：优先锁定 ID（若仍在线），其次主窗中心、光标所在屏、兜底主屏。
DisplayGeometry resolveTargetDisplay({
  required List<DisplayGeometry> displays,
  required DisplayGeometry primary,
  String? lockedDisplayId,
  Rect? preferredBounds,
  Offset? cursorPoint,
}) {
  if (lockedDisplayId != null && lockedDisplayId.isNotEmpty) {
    for (final d in displays) {
      if (d.id == lockedDisplayId) return d;
    }
  }
  if (preferredBounds != null) {
    final hit = selectDisplayForPoint(displays, preferredBounds.center);
    if (hit != null) return hit;
  }
  if (cursorPoint != null) {
    final hit = selectDisplayForPoint(displays, cursorPoint);
    if (hit != null) return hit;
  }
  return primary;
}

/// 从目标显示器工作区生成灵动岛顶部正中固定锚点。
IslandAnchor computeIslandAnchor(DisplayGeometry display) {
  final w = display.workArea;
  return IslandAnchor(
    displayId: display.id,
    centerX: w.left + w.width / 2,
    topY: w.top,
    workArea: w,
  );
}

/// 基于固定绝对锚点计算灵动岛目标矩形，并钳制在所属显示器可见工作区内。
Rect computeIslandRect({
  required IslandAnchor anchor,
  required double width,
  required double height,
}) {
  final work = anchor.workArea;
  final maxW = work.width > 1.0 ? work.width : 1.0;
  final maxH = work.height > 1.0 ? work.height : 1.0;
  final w = width.roundToDouble().clamp(1.0, maxW);
  final h = height.roundToDouble().clamp(1.0, maxH);
  final rawLeft = (anchor.centerX - w / 2).roundToDouble();
  final maxLeft = work.right - w;
  final left = maxLeft >= work.left
      ? rawLeft.clamp(work.left, maxLeft)
      : work.left;
  final maxTop = work.bottom - h;
  final top = maxTop >= work.top
      ? anchor.topY.roundToDouble().clamp(work.top, maxTop)
      : work.top;
  return Rect.fromLTWH(left, top, w, h);
}

/// 将主窗矩形钳制在目标显示器工作区内，避免拔掉外接屏后主窗恢复到屏幕外。
Rect clampRectToWorkArea(Rect rect, Rect workArea) {
  final maxW = workArea.width > 1.0 ? workArea.width : 1.0;
  final maxH = workArea.height > 1.0 ? workArea.height : 1.0;
  final w = rect.width.roundToDouble().clamp(1.0, maxW);
  final h = rect.height.roundToDouble().clamp(1.0, maxH);
  final maxLeft = workArea.right - w;
  final maxTop = workArea.bottom - h;
  final left = maxLeft >= workArea.left
      ? rect.left.roundToDouble().clamp(workArea.left, maxLeft)
      : workArea.left;
  final top = maxTop >= workArea.top
      ? rect.top.roundToDouble().clamp(workArea.top, maxTop)
      : workArea.top;
  return Rect.fromLTWH(left, top, w, h);
}
