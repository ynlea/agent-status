import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../data/desktop/desktop_platform.dart';
import '../../data/desktop/window_controller.dart';
import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../domain/sprout_growth.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import 'common/agent_icon.dart';
import 'common/brand_mark.dart';
import 'common/dashboard_card.dart';
import 'common/glass_surface.dart';
import 'common/model_icon.dart';
import 'common/smooth_scroll.dart';

/// 实时流向舞台的克制光学色调（降低大面积刺眼荧光绿，改用通透冰青玉色作为主流动光色）。
Color _opticalLiveColor(QingyaPalette c) =>
    Color.lerp(c.done, c.primary, c.isDark ? 0.36 : 0.32)!;

/// 光子彗头高亮核心色（带微珍珠白提亮，深浅双主题通透清晰）。
Color _opticalLiveBright(QingyaPalette c) => c.isDark
    ? Color.lerp(_opticalLiveColor(c), const Color(0xFFE8FFFA), 0.44)!
    : Color.lerp(_opticalLiveColor(c), const Color(0xFF2CC8B4), 0.24)!;

/// 中性金属光纤底轨色。
Color _opticalNeutralRail(QingyaPalette c) => c.isDark
    ? Color.lerp(c.border, Colors.white, 0.14)!
    : Color.lerp(c.border, c.textSecondary, 0.10)!;

/// 平滑过渡步进函数，用于端口淡入淡出与呼吸包络。
double _smoothStep(double edge0, double edge1, double x) {
  if (edge0 == edge1) return x < edge0 ? 0.0 : 1.0;
  final t = ((x - edge0) / (edge1 - edge0)).clamp(0.0, 1.0);
  return t * t * (3.0 - 2.0 * t);
}

/// 连续单调流向与呼吸时钟：
/// - 每条链路独立积分相位，彻底杜绝周期回绕跳变及 TPS 动态更新时的瞬移卡顿
/// - 通过 [ChangeNotifier] 直连 [CustomPainter.repaint]，动画帧零 Widget 重建
class SessionFlowAnimationClock extends ChangeNotifier {
  SessionFlowAnimationClock({
    double initialBreathPhase = 0.32,
  }) : _breathPhase = initialBreathPhase;

  static const double _breathPeriodSec = 4.4;
  static const double _dashSpeedPxPerSec = 17.5;

  double _elapsedSec = 0.0;
  double _breathPhase;
  double _dashOffset = 0.0;
  final Map<String, double> _phases = {};
  final Map<String, double> _rates = {};

  double get elapsedSec => _elapsedSec;

  /// 平滑呼吸曲线（0..1，余弦缓动，无折点）。
  double get breath => 0.5 - 0.5 * math.cos(_breathPhase * math.pi * 2);

  /// 中心脉冲涟漪线性相位（0..1，与呼吸同周期）。
  double get breathWave => _breathPhase;

  /// 待确认虚线连续位移（像素）。
  double get dashOffset => _dashOffset;

  double phaseFor(String id, [double fallback = 0.36]) =>
      _phases[id] ?? fallback;

  /// 同步各条工作链路速率（周期/秒），仅更新增量速度，绝不重置已有相位。
  void syncLinkRates(
    Map<String, double> nextRates,
    Map<String, double> seedPhases,
  ) {
    _rates
      ..clear()
      ..addAll(nextRates);
    _phases.removeWhere((k, _) => !nextRates.containsKey(k));
    for (final entry in nextRates.entries) {
      _phases.putIfAbsent(
        entry.key,
        () => (seedPhases[entry.key] ?? 0.36) % 1.0,
      );
    }
  }

  /// 按帧增量推进时钟与各链路连续相位（钳位 dt <= 120ms，兼容失焦 10 FPS 降频且切回前台不跳帧）。
  void advance(Duration dt) {
    final sec = (dt.inMicroseconds / 1000000.0).clamp(0.0, 0.12);
    if (sec <= 0) return;
    _elapsedSec += sec;
    _breathPhase = (_breathPhase + sec / _breathPeriodSec) % 1.0;
    _dashOffset = (_dashOffset + sec * _dashSpeedPxPerSec) % 10000.0;
    for (final entry in _rates.entries) {
      final cur = _phases[entry.key] ?? 0.0;
      _phases[entry.key] = (cur + sec * entry.value) % 1.0;
    }
    notifyListeners();
  }

  /// 计算单条入站链路光子到达中枢左端口时的脉冲响应（0..1）。
  double leftSocketPulseFor(String key) {
    final p = _phases[key];
    if (p == null) return 0.0;
    final d = _circularDist(p, 0.94);
    return math.exp(-(d * d) / (2 * 0.065 * 0.065));
  }

  /// 计算单条出站链路光子离开中枢右端口时的脉冲响应（0..1）。
  double rightSocketPulseFor(String key) {
    final p = _phases[key];
    if (p == null) return 0.0;
    final d = _circularDist(p, 0.06);
    return math.exp(-(d * d) / (2 * 0.065 * 0.065));
  }

  /// 计算入站光子到达中枢左端口时的微弱脉冲响应（0..1）。
  double leftSocketPulse(Iterable<String> leftWorkingKeys) {
    var peak = 0.0;
    for (final k in leftWorkingKeys) {
      final g1 = leftSocketPulseFor(k);
      if (g1 > peak) peak = g1;
    }
    return peak;
  }

  /// 计算出站光子离开中枢右端口时的微弱脉冲响应（0..1）。
  double rightSocketPulse(Iterable<String> rightWorkingKeys) {
    var peak = 0.0;
    for (final k in rightWorkingKeys) {
      final g1 = rightSocketPulseFor(k);
      if (g1 > peak) peak = g1;
    }
    return peak;
  }

  double _circularDist(double a, double b) {
    final d = (a - b).abs();
    return d > 0.5 ? 1.0 - d : d;
  }
}

/// 预采样等弧长三次贝塞尔曲线缓存，消除每帧 `Path.computeMetrics()` 带来的重算开销。
class _SampledFlowCurve {
  const _SampledFlowCurve({
    required this.fullPath,
    required this.points,
    required this.tangents,
    required this.totalLength,
    required this.from,
    required this.to,
  });

  final Path fullPath;
  final List<Offset> points;
  final List<Offset> tangents;
  final double totalLength;
  final Offset from;
  final Offset to;

  factory _SampledFlowCurve.between(Offset a, Offset b, {int samples = 64}) {
    final dx = (b.dx - a.dx).abs();
    final tension = (dx * 0.46).clamp(28.0, 260.0);
    final c1 = Offset(a.dx + tension, a.dy);
    final c2 = Offset(b.dx - tension, b.dy);
    final fullPath = Path()
      ..moveTo(a.dx, a.dy)
      ..cubicTo(c1.dx, c1.dy, c2.dx, c2.dy, b.dx, b.dy);

    const fineN = 128;
    final rawPts = List<Offset>.filled(fineN + 1, Offset.zero);
    final cumLen = List<double>.filled(fineN + 1, 0.0);
    for (var i = 0; i <= fineN; i++) {
      final u = i / fineN;
      final inv = 1.0 - u;
      final inv2 = inv * inv;
      final u2 = u * u;
      final x = inv2 * inv * a.dx +
          3 * inv2 * u * c1.dx +
          3 * inv * u2 * c2.dx +
          u2 * u * b.dx;
      final y = inv2 * inv * a.dy +
          3 * inv2 * u * c1.dy +
          3 * inv * u2 * c2.dy +
          u2 * u * b.dy;
      rawPts[i] = Offset(x, y);
      if (i > 0) {
        cumLen[i] = cumLen[i - 1] + (rawPts[i] - rawPts[i - 1]).distance;
      }
    }
    final total = cumLen[fineN];
    if (total <= 0.001) {
      return _SampledFlowCurve(
        fullPath: fullPath,
        points: [a, b],
        tangents: const [Offset(1, 0), Offset(1, 0)],
        totalLength: 0.0,
        from: a,
        to: b,
      );
    }

    final pts = List<Offset>.filled(samples + 1, Offset.zero);
    var cursor = 0;
    for (var i = 0; i <= samples; i++) {
      final target = total * (i / samples);
      while (cursor < fineN - 1 && cumLen[cursor + 1] < target) {
        cursor++;
      }
      final segStart = cumLen[cursor];
      final segLen = cumLen[cursor + 1] - segStart;
      final frac = segLen > 1e-6 ? ((target - segStart) / segLen).clamp(0.0, 1.0) : 0.0;
      pts[i] = Offset.lerp(rawPts[cursor], rawPts[cursor + 1], frac)!;
    }

    final tans = List<Offset>.filled(samples + 1, const Offset(1, 0));
    for (var i = 0; i <= samples; i++) {
      final prev = pts[math.max(0, i - 1)];
      final next = pts[math.min(samples, i + 1)];
      final diff = next - prev;
      final len = diff.distance;
      tans[i] = len > 1e-6 ? Offset(diff.dx / len, diff.dy / len) : const Offset(1, 0);
    }

    return _SampledFlowCurve(
      fullPath: fullPath,
      points: pts,
      tangents: tans,
      totalLength: total,
      from: a,
      to: b,
    );
  }

  ({Offset pos, Offset tangent}) sampleAt(double s) {
    final last = points.length - 1;
    if (last <= 0) return (pos: from, tangent: const Offset(1, 0));
    final scaled = s.clamp(0.0, 1.0) * last;
    final idx = scaled.floor().clamp(0, last - 1);
    final frac = scaled - idx;
    final pos = Offset.lerp(points[idx], points[idx + 1], frac)!;
    final t0 = tangents[idx];
    final t1 = tangents[idx + 1];
    final tx = t0.dx + (t1.dx - t0.dx) * frac;
    final ty = t0.dy + (t1.dy - t0.dy) * frac;
    final len = math.sqrt(tx * tx + ty * ty);
    final tan = len > 1e-6 ? Offset(tx / len, ty / len) : t0;
    return (pos: pos, tangent: tan);
  }

  Path extractSubPath(double sStart, double sEnd) {
    final p = Path();
    final a = sStart.clamp(0.0, 1.0);
    final b = sEnd.clamp(0.0, 1.0);
    if (b <= a + 1e-4 || points.length < 2) return p;

    final last = points.length - 1;
    final startPos = sampleAt(a).pos;
    final endPos = sampleAt(b).pos;
    p.moveTo(startPos.dx, startPos.dy);
    final firstIdx = (a * last).floor() + 1;
    final lastIdx = (b * last).ceil() - 1;
    for (var i = firstIdx; i <= lastIdx; i++) {
      if (i > 0 && i < last) {
        final pt = points[i];
        p.lineTo(pt.dx, pt.dy);
      }
    }
    p.lineTo(endPos.dx, endPos.dy);
    return p;
  }
}

/// 计算中枢侧边光学汇流排上的分布式接入纵坐标（保持自上而下严格保序，绝不交叉）。
@visibleForTesting
List<double> computeDistributedDockYs({
  required List<double> portYs,
  required double hubCenterY,
  required double hubHeight,
  Rect? laneViewport,
  bool isScrollable = false,
}) {
  final n = portYs.length;
  if (n == 0) return const [];
  if (n == 1 && !isScrollable) return [hubCenterY];

  final maxSpan = (hubHeight * 0.54).clamp(48.0, 128.0);
  if (isScrollable && laneViewport != null && laneViewport.height > 24) {
    final laneCenterY = laneViewport.center.dy;
    final laneHalfH = math.max(24.0, laneViewport.height * 0.5);
    return [
      for (final y in portYs)
        hubCenterY +
            ((y - laneCenterY) / laneHalfH).clamp(-1.0, 1.0) * (maxSpan * 0.5),
    ];
  }

  final indexed = [
    for (var i = 0; i < n; i++) (index: i, y: portYs[i]),
  ]..sort((a, b) => a.y.compareTo(b.y));

  final effectiveSpan = n <= 1 ? 0.0 : math.min(maxSpan, (n - 1) * 14.0);
  final result = List<double>.filled(n, hubCenterY);
  for (var rank = 0; rank < n; rank++) {
    final frac = n == 1 ? 0.5 : rank / (n - 1);
    result[indexed[rank].index] = hubCenterY + (frac - 0.5) * effectiveSpan;
  }
  return result;
}

class _ResolvedLinkGeometry {
  const _ResolvedLinkGeometry({
    required this.id,
    required this.cardPort,
    required this.hubDock,
    required this.edgeAlpha,
    required this.curve,
  });

  final String id;
  final Offset cardPort;
  final Offset hubDock;
  final double edgeAlpha;
  final _SampledFlowCurve curve;
}

/// 滚动感知的曲线与中枢分布式落点缓存：静止帧 100% 命中零重算，滚动帧零延迟实时贴合卡片边缘。
class _ScrollAwareFlowCache {
  _FlowGeometry _cachedGeo = const _FlowGeometry.empty();
  double _cachedLeftScroll = double.nan;
  double _cachedRightScroll = double.nan;
  bool _cachedLeftScrollable = false;
  bool _cachedRightScrollable = false;
  Map<String, _ResolvedLinkGeometry> _leftLinks = const {};
  Map<String, _ResolvedLinkGeometry> _rightLinks = const {};

  ({
    Map<String, _ResolvedLinkGeometry> left,
    Map<String, _ResolvedLinkGeometry> right,
  }) resolve({
    required _FlowGeometry geometry,
    required double leftScrollOffset,
    required double rightScrollOffset,
    required bool leftScrollable,
    required bool rightScrollable,
    required bool leftFadeTop,
    required bool leftFadeBottom,
    required bool rightFadeTop,
    required bool rightFadeBottom,
  }) {
    final hubRect = geometry.hubRect;
    if (hubRect == null) {
      return (left: const {}, right: const {});
    }
    final sameGeo = identical(_cachedGeo, geometry);
    final sameScroll =
        (_cachedLeftScroll - leftScrollOffset).abs() < 0.05 &&
            (_cachedRightScroll - rightScrollOffset).abs() < 0.05 &&
            _cachedLeftScrollable == leftScrollable &&
            _cachedRightScrollable == rightScrollable;
    if (sameGeo && sameScroll) {
      return (left: _leftLinks, right: _rightLinks);
    }

    _cachedGeo = geometry;
    _cachedLeftScroll = leftScrollOffset;
    _cachedRightScroll = rightScrollOffset;
    _cachedLeftScrollable = leftScrollable;
    _cachedRightScrollable = rightScrollable;

    final leftDelta = leftScrollOffset - geometry.leftScrollOffset;
    final rightDelta = rightScrollOffset - geometry.rightScrollOffset;

    _leftLinks = _buildSide(
      ports: geometry.leftPorts,
      scrollDelta: leftDelta,
      viewport: geometry.leftViewportRect,
      isScrollable: leftScrollable,
      fadeTop: leftFadeTop,
      fadeBottom: leftFadeBottom,
      hubEdgeX: hubRect.left,
      hubCenterY: hubRect.center.dy,
      hubHeight: hubRect.height,
      towardsHub: true,
    );
    _rightLinks = _buildSide(
      ports: geometry.rightPorts,
      scrollDelta: rightDelta,
      viewport: geometry.rightViewportRect,
      isScrollable: rightScrollable,
      fadeTop: rightFadeTop,
      fadeBottom: rightFadeBottom,
      hubEdgeX: hubRect.right,
      hubCenterY: hubRect.center.dy,
      hubHeight: hubRect.height,
      towardsHub: false,
    );
    return (left: _leftLinks, right: _rightLinks);
  }

  Map<String, _ResolvedLinkGeometry> _buildSide({
    required Map<String, Offset> ports,
    required double scrollDelta,
    required Rect? viewport,
    required bool isScrollable,
    required bool fadeTop,
    required bool fadeBottom,
    required double hubEdgeX,
    required double hubCenterY,
    required double hubHeight,
    required bool towardsHub,
  }) {
    if (ports.isEmpty) return const {};
    final activeEntries = <({String id, Offset port, double alpha})>[];
    for (final e in ports.entries) {
      final livePort = Offset(e.value.dx, e.value.dy - scrollDelta);
      final alpha = _laneEdgeAlpha(
        livePort.dy,
        viewport: viewport,
        isScrollable: isScrollable,
        fadeTop: fadeTop,
        fadeBottom: fadeBottom,
      );
      if (alpha <= 0.015) continue;
      activeEntries.add((id: e.key, port: livePort, alpha: alpha));
    }
    if (activeEntries.isEmpty) return const {};

    final dockYs = computeDistributedDockYs(
      portYs: [for (final a in activeEntries) a.port.dy],
      hubCenterY: hubCenterY,
      hubHeight: hubHeight,
      laneViewport: viewport,
      isScrollable: isScrollable,
    );
    final out = <String, _ResolvedLinkGeometry>{};
    for (var i = 0; i < activeEntries.length; i++) {
      final item = activeEntries[i];
      final dock = Offset(hubEdgeX, dockYs[i]);
      final curve = towardsHub
          ? _SampledFlowCurve.between(item.port, dock)
          : _SampledFlowCurve.between(dock, item.port);
      out[item.id] = _ResolvedLinkGeometry(
        id: item.id,
        cardPort: item.port,
        hubDock: dock,
        edgeAlpha: item.alpha,
        curve: curve,
      );
    }
    return out;
  }

  double _laneEdgeAlpha(
    double y, {
    required Rect? viewport,
    required bool isScrollable,
    required bool fadeTop,
    required bool fadeBottom,
  }) {
    if (!isScrollable || viewport == null) return 1.0;
    final topA = fadeTop
        ? _smoothStep(viewport.top - 4.0, viewport.top + 30.0, y)
        : (y >= viewport.top - 12.0 ? 1.0 : 0.0);
    final botA = fadeBottom
        ? (1.0 - _smoothStep(viewport.bottom - 30.0, viewport.bottom + 4.0, y))
        : (y <= viewport.bottom + 12.0 ? 1.0 : 0.0);
    return (topA * botA).clamp(0.0, 1.0);
  }
}

/// 实时会话流向图右侧去向聚合维度。
enum SessionFlowTargetMode {
  model,
  project,
  machine;

  String get labelZh => switch (this) {
        SessionFlowTargetMode.model => '按模型',
        SessionFlowTargetMode.project => '按项目',
        SessionFlowTargetMode.machine => '按设备',
      };

  String get laneTitleZh => switch (this) {
        SessionFlowTargetMode.model => '模型去向',
        SessionFlowTargetMode.project => '项目去向',
        SessionFlowTargetMode.machine => '设备去向',
      };
}

/// 左侧单个活跃会话流向节点视图数据。
class SessionFlowLeftNode {
  const SessionFlowLeftNode({
    required this.id,
    required this.session,
    required this.targetId,
    required this.targetLabel,
    required this.projectName,
    required this.machineLabel,
    required this.subagentCount,
    required this.tokens,
    this.modelName = '',
    this.tps,
    this.cacheHitRate,
    this.ttftMs,
  });

  final String id;
  final Session session;
  final String targetId;
  final String targetLabel;
  final String projectName;
  final String machineLabel;
  final int subagentCount;
  final int tokens;
  final String modelName;
  final double? tps;
  final double? cacheHitRate;
  final int? ttftMs;

  bool get isWorking => session.state == SessionState.working;
  bool get isConfirm => session.state == SessionState.confirm;
  bool get isLive => isWorking || isConfirm;
}

/// 右侧消耗去向聚合节点视图数据（模型 / 项目 / 设备）。
class SessionFlowTargetNode {
  const SessionFlowTargetNode({
    required this.id,
    required this.title,
    required this.mode,
    required this.sessionIds,
    required this.workingCount,
    required this.confirmCount,
    required this.totalTokens,
    required this.avgTps,
    required this.shareRatio,
    this.quotaRemainingPct,
    this.quotaRateLimited = false,
    this.isAgentFallback = false,
    this.agentHint = '',
    this.platformHint = '',
    this.machineOnline = true,
  });

  final String id;
  final String title;
  final SessionFlowTargetMode mode;
  final List<String> sessionIds;
  final int workingCount;
  final int confirmCount;
  final int totalTokens;
  final double avgTps;
  final double shareRatio;
  final double? quotaRemainingPct;
  final bool quotaRateLimited;
  final bool isAgentFallback;
  final String agentHint;
  final String platformHint;
  final bool machineOnline;

  int get sessionCount => sessionIds.length;
  bool get hasWorking => workingCount > 0;
  bool get hasConfirmOnly => workingCount == 0 && confirmCount > 0;
}

/// 中央「轻芽会话中枢」核心指标汇总。
class SessionFlowHubMetrics {
  const SessionFlowHubMetrics({
    required this.heroValue,
    required this.heroUnit,
    required this.heroLabel,
    required this.heroRightNote,
    required this.workingCount,
    required this.confirmCount,
    required this.doneCount,
    required this.activeCount,
    required this.activeUsageTotal,
    required this.machineCount,
    required this.projectCount,
    required this.isDormant,
    required this.sproutStage,
    this.avgCacheHitRate,
    this.avgTtftMs,
  });

  final String heroValue;
  final String heroUnit;
  final String heroLabel;
  final String heroRightNote;
  final int workingCount;
  final int confirmCount;
  final int doneCount;
  final int activeCount;
  final int activeUsageTotal;
  final int machineCount;
  final int projectCount;
  final bool isDormant;
  final SproutStage sproutStage;
  final double? avgCacheHitRate;
  final int? avgTtftMs;
}

/// 三栏实时会话流向图完整只读视图模型（纯函数构建，便于单元测试）。
class SessionFlowViewModel {
  const SessionFlowViewModel({
    required this.leftNodes,
    required this.rightTargets,
    required this.hub,
  });

  final List<SessionFlowLeftNode> leftNodes;
  final List<SessionFlowTargetNode> rightTargets;
  final SessionFlowHubMetrics hub;

  bool get hasLiveCurves => leftNodes.any((n) => n.isLive);
}

String _sessionCompositeKey(String machineId, String agent, String sessionId) =>
    '$machineId|$agent|$sessionId';

String _shortModelLabel(String raw) {
  final t = raw.trim();
  if (t.isEmpty) return '';
  final slash = t.lastIndexOf('/');
  return slash >= 0 && slash + 1 < t.length ? t.substring(slash + 1) : t;
}

/// 匹配模型或代理对应的最紧张订阅额度剩余百分比（无匹配时返回 null）。
({double? remainingPct, bool rateLimited}) _matchQuotaForTarget({
  required String modelName,
  required Set<String> agents,
  required List<AgentQuotaSnapshot> quotas,
}) {
  if (quotas.isEmpty) return (remainingPct: null, rateLimited: false);
  final modelLower = modelName.trim().toLowerCase();
  final agentLowers = {for (final a in agents) a.trim().toLowerCase()};

  double? bestBucketRem;
  double? bestAgentRem;
  var rateLimited = false;

  for (final q in quotas) {
    final qAgent = q.agent.trim().toLowerCase();
    final sameAgent = agentLowers.contains(qAgent);
    if (!sameAgent && modelLower.isEmpty) continue;

    // 1. 优先尝试按桶名/标识精确关联模型家族（如 sonnet / opus / gpt / gemini / pro）
    if (modelLower.isNotEmpty) {
      for (final b in q.activeBuckets) {
        final key = '${b.id} ${b.label}'.toLowerCase();
        final matchedModel = (modelLower.contains('opus') && key.contains('opus')) ||
            (modelLower.contains('sonnet') && key.contains('sonnet')) ||
            (modelLower.contains('haiku') && key.contains('haiku')) ||
            (modelLower.contains('gemini') && key.contains('gemini')) ||
            (modelLower.contains('pro') && key.contains('pro')) ||
            (modelLower.contains('flash') && key.contains('flash'));
        if (matchedModel) {
          final rem = b.effectiveRemainingPct;
          if (rem != null && (bestBucketRem == null || rem < bestBucketRem)) {
            bestBucketRem = rem;
          }
        }
      }
    }

    // 2. 同代理回退最紧张窗口余量
    if (sameAgent) {
      if (q.isRateLimited) rateLimited = true;
      final rem = q.lowestRemainingPct;
      if (rem != null && (bestAgentRem == null || rem < bestAgentRem)) {
        bestAgentRem = rem;
      }
    }
  }

  return (
    remainingPct: bestBucketRem ?? bestAgentRem,
    rateLimited: rateLimited,
  );
}

/// 将实时会话、历史明细、今日概览指标与订阅额度组装为三栏流向视图模型。
SessionFlowViewModel buildSessionFlowViewModel({
  required List<Session> sessions,
  required List<Machine> machines,
  required Map<String, int> childCountByParent,
  required List<SessionHistoryItem> historyItems,
  required SessionFlowTargetMode targetMode,
  UsageMetrics? todayMetrics,
  List<AgentQuotaSnapshot> quotas = const [],
  bool connected = true,
}) {
  final machineById = {for (final m in machines) m.machineId: m};
  final historyByKey = <String, SessionHistoryItem>{};
  for (final item in historyItems) {
    final key = _sessionCompositeKey(item.machineId, item.agent, item.sessionId);
    historyByKey.putIfAbsent(key, () => item);
  }

  final leftNodes = <SessionFlowLeftNode>[];
  final targetBuckets = <String, _TargetAccumulator>{};
  final distinctMachines = <String>{};
  final distinctProjects = <String>{};

  var workingCount = 0;
  var confirmCount = 0;
  var doneCount = 0;
  var activeUsageTotal = 0;
  var workingTpsSum = 0.0;
  var workingTpsCount = 0;
  var cacheWeightedSum = 0.0;
  var cacheWeightTotal = 0;
  var ttftSum = 0;
  var ttftCount = 0;

  for (final s in sessions) {
    final key = _sessionCompositeKey(s.machineId, s.agent, s.sessionId);
    final hist = historyByKey[key];
    final machine = machineById[s.machineId];
    final machineLabel = (s.machineName ?? '').trim().isNotEmpty
        ? s.machineName!.trim()
        : (machine?.machineName.trim().isNotEmpty == true
            ? machine!.machineName.trim()
            : s.machineId);
    final proj = shortProjectName(s);
    final modelRaw = hist != null && hist.models.isNotEmpty
        ? _shortModelLabel(hist.models.first)
        : '';
    final tokens = math.max(s.realUsage ?? 0, hist?.metrics.realUsage ?? 0);
    final tps = hist?.metrics.avgTps;
    final cacheRate = hist?.metrics.effectiveCacheHitRate;
    final ttftMs = hist?.metrics.avgTtftMs;
    final subCount =
        math.max(childCountByParent[key] ?? 0, hist?.subagentCount ?? 0);

    if (s.machineId.isNotEmpty) distinctMachines.add(s.machineId);
    if (proj.isNotEmpty) distinctProjects.add(proj);
    activeUsageTotal += tokens;

    switch (s.state) {
      case SessionState.working:
        workingCount++;
        if (tps != null && tps > 0) {
          workingTpsSum += tps;
          workingTpsCount++;
        }
      case SessionState.confirm:
        confirmCount++;
      case SessionState.done:
        doneCount++;
      case SessionState.idle:
        break;
    }

    if (cacheRate != null) {
      final weight = tokens > 0 ? tokens : 1;
      cacheWeightedSum += cacheRate * weight;
      cacheWeightTotal += weight;
    }
    if (ttftMs != null && ttftMs > 0) {
      ttftSum += ttftMs;
      ttftCount++;
    }

    // 按当前所选右侧维度计算归属目标
    final String targetId;
    final String targetLabel;
    var isAgentFallback = false;
    switch (targetMode) {
      case SessionFlowTargetMode.model:
        if (modelRaw.isNotEmpty) {
          targetId = 'model:${modelRaw.toLowerCase()}';
          targetLabel = modelRaw;
        } else {
          final fallbackName = agentDisplayName(s.agent);
          targetId = 'agent:${s.agent.toLowerCase()}';
          targetLabel = fallbackName;
          isAgentFallback = true;
        }
      case SessionFlowTargetMode.project:
        final pLabel = proj.isNotEmpty ? proj : '未命名工作区';
        targetId = 'project:${pLabel.toLowerCase()}';
        targetLabel = pLabel;
      case SessionFlowTargetMode.machine:
        final mLabel = machineLabel.isNotEmpty ? machineLabel : '本机设备';
        targetId = 'machine:${s.machineId.isNotEmpty ? s.machineId : mLabel}';
        targetLabel = mLabel;
    }

    leftNodes.add(
      SessionFlowLeftNode(
        id: key,
        session: s,
        targetId: targetId,
        targetLabel: targetLabel,
        projectName: proj,
        machineLabel: machineLabel,
        subagentCount: subCount,
        tokens: tokens,
        modelName: modelRaw,
        tps: tps,
        cacheHitRate: cacheRate,
        ttftMs: ttftMs,
      ),
    );

    final acc = targetBuckets.putIfAbsent(
      targetId,
      () => _TargetAccumulator(
        id: targetId,
        title: targetLabel,
        isAgentFallback: isAgentFallback,
        agentHint: s.agent,
        platformHint: machine?.platform ?? '',
        machineOnline: machine?.online ?? true,
        modelName: modelRaw,
      ),
    );
    acc.sessionIds.add(key);
    acc.agents.add(s.agent);
    acc.totalTokens += tokens;
    if (s.state == SessionState.working) {
      acc.workingCount++;
      if (tps != null && tps > 0) {
        acc.tpsSum += tps;
        acc.tpsCount++;
      }
    } else if (s.state == SessionState.confirm) {
      acc.confirmCount++;
    }
  }

  final activeCount = sessions.length;
  final isDormant = activeCount == 0;
  final denominatorTokens = activeUsageTotal > 0 ? activeUsageTotal : 1;

  final rightTargets = targetBuckets.values.map((acc) {
    final quotaMatch = targetMode == SessionFlowTargetMode.model
        ? _matchQuotaForTarget(
            modelName: acc.modelName,
            agents: acc.agents,
            quotas: quotas,
          )
        : (remainingPct: null, rateLimited: false);
    return SessionFlowTargetNode(
      id: acc.id,
      title: acc.title,
      mode: targetMode,
      sessionIds: List.unmodifiable(acc.sessionIds),
      workingCount: acc.workingCount,
      confirmCount: acc.confirmCount,
      totalTokens: acc.totalTokens,
      avgTps: acc.tpsCount > 0 ? acc.tpsSum / acc.tpsCount : 0,
      shareRatio: activeUsageTotal > 0
          ? (acc.totalTokens / denominatorTokens).clamp(0.0, 1.0)
          : (acc.sessionIds.length / math.max(1, activeCount)).clamp(0.0, 1.0),
      quotaRemainingPct: quotaMatch.remainingPct,
      quotaRateLimited: quotaMatch.rateLimited,
      isAgentFallback: acc.isAgentFallback,
      agentHint: acc.agentHint,
      platformHint: acc.platformHint,
      machineOnline: acc.machineOnline,
    );
  }).toList()
    ..sort((a, b) {
      final liveCmp =
          (b.workingCount + b.confirmCount).compareTo(a.workingCount + a.confirmCount);
      if (liveCmp != 0) return liveCmp;
      final tokCmp = b.totalTokens.compareTo(a.totalTokens);
      if (tokCmp != 0) return tokCmp;
      return b.sessionCount.compareTo(a.sessionCount);
    });

  // 中枢聚合口径：优先当前活跃会话实测均值，缺失时平稳回退今日汇总口径
  final avgCache = cacheWeightTotal > 0
      ? (cacheWeightedSum / cacheWeightTotal).clamp(0.0, 1.0)
      : todayMetrics?.effectiveCacheHitRate;
  final avgTtft = ttftCount > 0
      ? (ttftSum / ttftCount).round()
      : todayMetrics?.avgTtftMs;

  final todayTok = todayMetrics?.realUsage ?? 0;
  final sproutGrowth = SproutGrowthState.compute(
    connected: connected,
    confirmCount: confirmCount,
    workingCount: workingCount,
    doneCount: doneCount,
    todayTokens: todayTok > 0 ? todayTok : activeUsageTotal,
    todayEvents: todayMetrics?.eventCount ?? activeCount,
    todayMetrics: todayMetrics,
  );

  // 中枢主数字（真实口径分级回退，杜绝虚构数字）
  final String heroValue;
  final String heroUnit;
  final String heroLabel;
  final String heroRightNote;

  if (isDormant) {
    heroValue = '0';
    heroUnit = '活跃';
    heroLabel = '静息待命中 · 等待新会话';
    heroRightNote = todayTok > 0 ? '今日 ${formatTokens(todayTok)}' : '';
  } else if (workingTpsCount > 0) {
    final workingAvgTps = workingTpsSum / workingTpsCount;
    heroValue = formatTps(workingAvgTps, withUnit: false);
    heroUnit = 'tok/s';
    heroLabel = '实时平均流速';
    heroRightNote =
        activeUsageTotal > 0 ? '${formatTokens(activeUsageTotal)} 累计' : '';
  } else if (workingCount > 0 &&
      todayMetrics?.avgTps != null &&
      todayMetrics!.avgTps! > 0) {
    heroValue = formatTps(todayMetrics.avgTps, withUnit: false);
    heroUnit = 'tok/s';
    heroLabel = '今日平均流速';
    heroRightNote =
        activeUsageTotal > 0 ? '${formatTokens(activeUsageTotal)} 累计' : '';
  } else if (activeUsageTotal > 0) {
    final rawTok = formatTokens(activeUsageTotal, empty: '0');
    heroValue = rawTok;
    heroUnit = 'tokens';
    heroLabel = '活跃累计消耗';
    heroRightNote = '$activeCount 路会话';
  } else {
    heroValue = '$activeCount';
    heroUnit = '路会话';
    heroLabel = '当前活跃会话';
    heroRightNote = todayTok > 0 ? '今日 ${formatTokens(todayTok)}' : '';
  }

  return SessionFlowViewModel(
    leftNodes: leftNodes,
    rightTargets: rightTargets,
    hub: SessionFlowHubMetrics(
      heroValue: heroValue,
      heroUnit: heroUnit,
      heroLabel: heroLabel,
      heroRightNote: heroRightNote,
      workingCount: workingCount,
      confirmCount: confirmCount,
      doneCount: doneCount,
      activeCount: activeCount,
      activeUsageTotal: activeUsageTotal,
      machineCount: distinctMachines.length,
      projectCount: distinctProjects.length,
      isDormant: isDormant,
      sproutStage: sproutGrowth.stage,
      avgCacheHitRate: avgCache,
      avgTtftMs: avgTtft,
    ),
  );
}

class _TargetAccumulator {
  _TargetAccumulator({
    required this.id,
    required this.title,
    required this.isAgentFallback,
    required this.agentHint,
    required this.platformHint,
    required this.machineOnline,
    required this.modelName,
  });

  final String id;
  final String title;
  final bool isAgentFallback;
  final String agentHint;
  final String platformHint;
  final bool machineOnline;
  final String modelName;
  final List<String> sessionIds = [];
  final Set<String> agents = {};
  int workingCount = 0;
  int confirmCount = 0;
  int totalTokens = 0;
  double tpsSum = 0;
  int tpsCount = 0;
}

/// 轻芽桌面宽屏「实时会话流向中枢」舞台：
/// 左栏活跃会话 ── 中央轻芽会话统计中枢 ── 右栏消耗去向（按模型 / 按项目 / 按设备）。
class SessionLiveFlowPanel extends StatefulWidget {
  const SessionLiveFlowPanel({
    super.key,
    required this.viewModel,
    required this.targetMode,
    required this.onSelectSession,
    this.availableHeight,
    this.sproutEnabled = true,
  });

  final SessionFlowViewModel viewModel;
  final SessionFlowTargetMode targetMode;
  final ValueChanged<Session> onSelectSession;
  /// 宿主视口当前剩余可用高度，用于在大屏下撑满主舞台并实现真正垂直居中。
  final double? availableHeight;
  final bool sproutEnabled;

  @override
  State<SessionLiveFlowPanel> createState() => _SessionLiveFlowPanelState();
}

class _SessionLiveFlowPanelState extends State<SessionLiveFlowPanel>
    with SingleTickerProviderStateMixin {
  static const int _denseThreshold = 6;
  static const String _completedGroupKey = '__completed_group__';

  late final SessionFlowAnimationClock _clock;
  late final Ticker _ticker;
  Duration? _lastTickElapsed;
  StreamSubscription<DesktopWindowMode>? _desktopModeSub;
  StreamSubscription<bool>? _desktopFocusSub;
  bool _desktopBackgrounded = false;
  bool _desktopFocused = true;

  final QingyaScrollController _leftScrollCtrl = QingyaScrollController();
  final QingyaScrollController _rightScrollCtrl = QingyaScrollController();
  final ValueNotifier<({bool top, bool bottom})> _leftFadeNotifier =
      ValueNotifier((top: false, bottom: false));
  final ValueNotifier<({bool top, bool bottom})> _rightFadeNotifier =
      ValueNotifier((top: false, bottom: false));
  final _ScrollAwareFlowCache _curveCache = _ScrollAwareFlowCache();
  late final Listenable _dynamicRepaintListenable;

  final GlobalKey _stageKey = GlobalKey();
  final GlobalKey _hubKey = GlobalKey();
  final GlobalKey _leftViewportKey = GlobalKey();
  final GlobalKey _rightViewportKey = GlobalKey();
  final GlobalKey _leftScrollViewKey = GlobalKey();
  final GlobalKey _rightScrollViewKey = GlobalKey();
  final Map<String, GlobalKey> _leftKeys = {};
  final Map<String, GlobalKey> _rightKeys = {};

  _FlowGeometry _geometry = const _FlowGeometry.empty();
  bool _measureScheduled = false;

  String? _hoveredLeftId;
  String? _hoveredRightId;
  String? _pinnedRightId;
  bool _showCompletedGroup = false;

  @override
  void initState() {
    super.initState();
    _clock = SessionFlowAnimationClock();
    _ticker = createTicker(_handleTick);
    _dynamicRepaintListenable = Listenable.merge([
      _clock,
      _leftScrollCtrl,
      _rightScrollCtrl,
    ]);
    _leftScrollCtrl.addListener(_syncScrollFades);
    _rightScrollCtrl.addListener(_syncScrollFades);
    if (isQingyaDesktop) {
      final wc = QingyaWindowController.instance;
      _desktopBackgrounded = wc.isBackground;
      _desktopFocused = !wc.isReady || wc.isFocused;
      _desktopModeSub = wc.modeStream.listen((mode) {
        final nextBg = mode != DesktopWindowMode.normal;
        if (_desktopBackgrounded == nextBg) return;
        _desktopBackgrounded = nextBg;
        if (mounted) _syncFlowAnimation();
      });
      _desktopFocusSub = wc.focusStream.listen((focused) {
        if (_desktopFocused == focused) return;
        _desktopFocused = focused;
        _lastTickElapsed = null;
      });
    }
    _syncClockRates();
    _scheduleMeasure();
  }

  void _syncScrollFades() {
    _updateFadeFor(_leftScrollCtrl, _leftFadeNotifier);
    _updateFadeFor(_rightScrollCtrl, _rightFadeNotifier);
  }

  void _updateFadeFor(
    ScrollController ctrl,
    ValueNotifier<({bool top, bool bottom})> notifier,
  ) {
    if (ctrl.positions.length != 1) {
      if (notifier.value.top || notifier.value.bottom) {
        notifier.value = (top: false, bottom: false);
      }
      return;
    }
    final pos = ctrl.positions.first;
    final top = pos.maxScrollExtent > 1.0 && pos.pixels > 2.0;
    final bottom =
        pos.maxScrollExtent > 1.0 && pos.pixels < pos.maxScrollExtent - 2.0;
    if (notifier.value.top != top || notifier.value.bottom != bottom) {
      notifier.value = (top: top, bottom: bottom);
    }
  }

  void _handleTick(Duration elapsed) {
    final prev = _lastTickElapsed;
    if (prev == null) {
      _lastTickElapsed = elapsed;
      return;
    }
    final dt = elapsed - prev;
    final minInterval = (isQingyaDesktop && !_desktopFocused)
        ? QingyaMotion.unfocusedFrameInterval
        : QingyaMotion.ambientFrameInterval;
    if (dt < minInterval) return;
    _lastTickElapsed = elapsed;
    _clock.advance(dt);
  }

  void _syncClockRates() {
    final vm = widget.viewModel;
    final rates = <String, double>{};
    final seeds = <String, double>{};
    for (var i = 0; i < vm.leftNodes.length; i++) {
      final n = vm.leftNodes[i];
      if (!n.isWorking) continue;
      final tps = n.tps ?? 0;
      final speedScale =
          tps > 0 ? (0.85 + tps / 170.0).clamp(0.85, 1.55) : 1.0;
      final key = 'L:${n.id}';
      rates[key] = 0.36 * speedScale;
      seeds[key] = (0.14 + i * 0.29) % 1.0;
    }
    for (var i = 0; i < vm.rightTargets.length; i++) {
      final t = vm.rightTargets[i];
      if (!t.hasWorking) continue;
      final speedScale = t.avgTps > 0
          ? (0.90 + t.avgTps / 190.0).clamp(0.88, 1.55)
          : 1.0;
      final key = 'R:${t.id}';
      rates[key] = 0.36 * speedScale;
      seeds[key] = (0.28 + i * 0.23) % 1.0;
    }
    _clock.syncLinkRates(rates, seeds);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncFlowAnimation();
  }

  @override
  void didUpdateWidget(covariant SessionLiveFlowPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.targetMode != widget.targetMode) {
      _hoveredRightId = null;
      _pinnedRightId = null;
      if (_rightScrollCtrl.hasClients) {
        _rightScrollCtrl.jumpTo(0);
      }
    }
    _syncClockRates();
    _syncFlowAnimation();
    _scheduleMeasure();
  }

  @override
  void dispose() {
    unawaited(_desktopModeSub?.cancel() ?? Future.value());
    unawaited(_desktopFocusSub?.cancel() ?? Future.value());
    _leftScrollCtrl.removeListener(_syncScrollFades);
    _rightScrollCtrl.removeListener(_syncScrollFades);
    _leftScrollCtrl.dispose();
    _rightScrollCtrl.dispose();
    _leftFadeNotifier.dispose();
    _rightFadeNotifier.dispose();
    _ticker.dispose();
    _clock.dispose();
    super.dispose();
  }

  void _syncFlowAnimation() {
    final reduced = QingyaMotion.isReduced(context);
    final visible = ShellBranchScope.isVisibleOf(context);
    final tickerEnabled = TickerMode.valuesOf(context).enabled;
    final shouldRun = !reduced &&
        visible &&
        tickerEnabled &&
        !_desktopBackgrounded &&
        widget.viewModel.hasLiveCurves;
    if (shouldRun) {
      if (!_ticker.isActive) {
        _lastTickElapsed = null;
        _ticker.start();
      }
    } else {
      if (_ticker.isActive) {
        _ticker.stop();
        _lastTickElapsed = null;
      }
    }
  }

  GlobalKey _keyFor(Map<String, GlobalKey> pool, String id) =>
      pool.putIfAbsent(id, GlobalKey.new);

  void _scheduleMeasure() {
    if (_measureScheduled) return;
    _measureScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _measureScheduled = false;
      if (!mounted) return;
      _measureAnchors();
      _syncScrollFades();
    });
  }

  void _measureAnchors() {
    final stageObj = _stageKey.currentContext?.findRenderObject();
    if (stageObj is! RenderBox || !stageObj.hasSize) return;
    final origin = stageObj.localToGlobal(Offset.zero);

    Rect? measureRect(GlobalKey key) {
      final obj = key.currentContext?.findRenderObject();
      if (obj is RenderBox && obj.hasSize) {
        final tl = obj.localToGlobal(Offset.zero) - origin;
        return tl & obj.size;
      }
      return null;
    }

    final hubRect = measureRect(_hubKey);
    final leftViewportRect = measureRect(_leftViewportKey);
    final rightViewportRect = measureRect(_rightViewportKey);

    final leftPorts = <String, Offset>{};
    for (final entry in _leftKeys.entries) {
      final obj = entry.value.currentContext?.findRenderObject();
      if (obj is RenderBox && obj.hasSize) {
        final tl = obj.localToGlobal(Offset.zero) - origin;
        leftPorts[entry.key] =
            Offset(tl.dx + obj.size.width, tl.dy + obj.size.height / 2);
      }
    }

    final rightPorts = <String, Offset>{};
    for (final entry in _rightKeys.entries) {
      final obj = entry.value.currentContext?.findRenderObject();
      if (obj is RenderBox && obj.hasSize) {
        final tl = obj.localToGlobal(Offset.zero) - origin;
        rightPorts[entry.key] = Offset(tl.dx, tl.dy + obj.size.height / 2);
      }
    }

    final leftOffset =
        _leftScrollCtrl.positions.length == 1 ? _leftScrollCtrl.positions.first.pixels : 0.0;
    final rightOffset =
        _rightScrollCtrl.positions.length == 1 ? _rightScrollCtrl.positions.first.pixels : 0.0;

    final next = _FlowGeometry(
      hubRect: hubRect,
      leftViewportRect: leftViewportRect,
      rightViewportRect: rightViewportRect,
      leftScrollOffset: leftOffset,
      rightScrollOffset: rightOffset,
      leftPorts: leftPorts,
      rightPorts: rightPorts,
    );
    if (!next.closeTo(_geometry)) {
      setState(() => _geometry = next);
    }
  }

  _SpotlightState _resolveSpotlight(
    QingyaPalette c,
    List<SessionFlowLeftNode> visibleLeft,
    List<SessionFlowLeftNode> foldedCalmNodes,
    List<SessionFlowTargetNode> visibleRight,
  ) {
    final focusLeft = <String>{};
    final focusRight = <String>{};
    String? calloutText;
    Color? calloutColor;

    if (_hoveredLeftId == _completedGroupKey && foldedCalmNodes.isNotEmpty) {
      focusLeft.add(_completedGroupKey);
      var groupTokens = 0;
      for (final n in foldedCalmNodes) {
        focusRight.add(n.targetId);
        groupTokens += n.tokens;
      }
      final tokText = groupTokens > 0 ? ' · ${formatTokens(groupTokens)}' : '';
      calloutText = '已完成分组 · ${foldedCalmNodes.length} 条会话$tokText';
      calloutColor = c.textSecondary;
    } else if (_hoveredLeftId != null) {
      for (final node in visibleLeft) {
        if (node.id == _hoveredLeftId) {
          focusLeft.add(node.id);
          focusRight.add(node.targetId);
          final speedOrTok = (node.tps != null && node.tps! > 0)
              ? formatTps(node.tps)
              : (node.tokens > 0
                  ? formatTokens(node.tokens)
                  : node.session.state.labelZh);
          calloutText =
              '${agentDisplayName(node.session.agent)} → ${node.targetLabel} · $speedOrTok';
          calloutColor = node.isConfirm
              ? c.working
              : (node.isWorking ? _opticalLiveColor(c) : c.textTertiary);
          break;
        }
      }
    } else {
      final activeRightId = _hoveredRightId ?? _pinnedRightId;
      if (activeRightId != null) {
        for (final t in visibleRight) {
          if (t.id == activeRightId) {
            focusRight.add(t.id);
            for (final n in visibleLeft) {
              if (n.targetId == t.id) focusLeft.add(n.id);
            }
            if (foldedCalmNodes.any((n) => n.targetId == t.id)) {
              focusLeft.add(_completedGroupKey);
            }
            final tokText = t.totalTokens > 0
                ? ' · ${formatTokens(t.totalTokens)}'
                : '';
            calloutText = '${t.title} · ${t.sessionCount} 会话$tokText';
            calloutColor = t.hasWorking
                ? _opticalLiveColor(c)
                : (t.hasConfirmOnly ? c.working : c.textTertiary);
            break;
          }
        }
      }
    }

    return _SpotlightState(
      focusLeft: focusLeft,
      focusRight: focusRight,
      calloutText: calloutText,
      calloutColor: calloutColor,
    );
  }

  /// 构建左右独立轻滚通道：内容未超一屏时垂直居中，超出时平滑独立滚动并带上下渐隐遮罩。
  Widget _buildSideLane({
    required GlobalKey viewportKey,
    required GlobalKey scrollViewKey,
    required ScrollController controller,
    required ValueNotifier<({bool top, bool bottom})> fadeNotifier,
    required bool lockedStage,
    required Widget header,
    required double headerGap,
    required List<Widget> items,
  }) {
    if (!lockedStage) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          header,
          SizedBox(height: headerGap),
          ...items,
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        header,
        SizedBox(height: headerGap),
        Expanded(
          child: KeyedSubtree(
            key: viewportKey,
            child: ValueListenableBuilder<({bool top, bool bottom})>(
              valueListenable: fadeNotifier,
              builder: (context, fade, child) {
                if (!fade.top && !fade.bottom) return child!;
                return ShaderMask(
                  blendMode: BlendMode.dstIn,
                  shaderCallback: (rect) => LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      fade.top ? Colors.transparent : Colors.white,
                      Colors.white,
                      Colors.white,
                      fade.bottom ? Colors.transparent : Colors.white,
                    ],
                    stops: const [0.0, 0.055, 0.945, 1.0],
                  ).createShader(rect),
                  child: child,
                );
              },
              child: KeyedSubtree(
                key: scrollViewKey,
                child: LayoutBuilder(
                  builder: (context, laneBox) {
                    return ScrollConfiguration(
                      behavior: ScrollConfiguration.of(context)
                          .copyWith(scrollbars: false),
                      child: SingleChildScrollView(
                        controller: controller,
                        physics: qingyaScrollPhysics(),
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            minHeight: math.max(0.0, laneBox.maxHeight - 8),
                          ),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: items,
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final vm = widget.viewModel;
    final allLeft = vm.leftNodes;
    final allRight = vm.rightTargets;

    final liveLeft = <SessionFlowLeftNode>[
      for (final n in allLeft)
        if (n.isLive) n,
    ];
    final calmLeft = <SessionFlowLeftNode>[
      for (final n in allLeft)
        if (!n.isLive) n,
    ];

    // 当同时存在实时运行/待确认会话与较多条目时，将「已完成」自动折叠为底部可展开分组，聚焦活流。
    final canFoldCalm = liveLeft.isNotEmpty &&
        calmLeft.isNotEmpty &&
        allLeft.length > _denseThreshold;
    final calmFolded = canFoldCalm && !_showCompletedGroup;
    final visibleLeft = calmFolded ? liveLeft : [...liveLeft, ...calmLeft];
    final foldedCalmNodes = calmFolded ? calmLeft : const <SessionFlowLeftNode>[];

    // 清理已经移出视口的旧 GlobalKey，避免引用堆积
    final activeLeftIds = {
      for (final n in visibleLeft) n.id,
      if (calmFolded) _completedGroupKey,
    };
    _leftKeys.removeWhere((k, _) => !activeLeftIds.contains(k));
    final activeRightIds = {for (final t in allRight) t.id};
    _rightKeys.removeWhere((k, _) => !activeRightIds.contains(k));

    final spotlight =
        _resolveSpotlight(c, visibleLeft, foldedCalmNodes, allRight);

    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = constraints.maxWidth;
        final ultraSpacious = maxWidth >= 1440;
        final spacious = maxWidth >= 1040;
        final screenH = MediaQuery.sizeOf(context).height;
        final lockedStage = !vm.hub.isDormant && constraints.hasBoundedHeight;

        // 超宽屏收敛三栏核心跨度并居中，避免曲线被拉得过平，同时背景点阵与坐标轴仍铺满全幅。
        final contentSpan = math.min(maxWidth, ultraSpacious ? 1560.0 : maxWidth);
        final leftWidth = ultraSpacious
            ? (contentSpan * 0.27).clamp(352.0, 428.0)
            : (spacious
                ? (contentSpan * 0.285).clamp(276.0, 368.0)
                : (contentSpan * 0.285).clamp(206.0, 288.0));
        final rightWidth = ultraSpacious
            ? (contentSpan * 0.245).clamp(316.0, 388.0)
            : (spacious
                ? (contentSpan * 0.255).clamp(248.0, 326.0)
                : (contentSpan * 0.255).clamp(186.0, 258.0));
        final hubWidth = ultraSpacious
            ? (contentSpan * 0.20).clamp(284.0, 316.0)
            : (spacious
                ? (contentSpan * 0.225).clamp(242.0, 276.0)
                : (contentSpan * 0.275).clamp(214.0, 240.0));

        final double stageHeightEstimate;
        if (lockedStage) {
          stageHeightEstimate = (constraints.maxHeight - 30.0).clamp(320.0, 1400.0);
        } else if (vm.hub.isDormant) {
          stageHeightEstimate = widget.availableHeight != null
              ? (widget.availableHeight! - 260.0).clamp(320.0, 620.0)
              : 360.0;
        } else if (widget.availableHeight != null) {
          stageHeightEstimate =
              (widget.availableHeight! - 36.0).clamp(400.0, 1180.0);
        } else {
          stageHeightEstimate = (screenH - 220.0).clamp(420.0, 1020.0);
        }

        final leftVisualCount = visibleLeft.length + (calmFolded ? 1 : 0);
        final leftDense = leftVisualCount > _denseThreshold ||
            (stageHeightEstimate < 560 && leftVisualCount >= 5);
        final rightDense = allRight.length > _denseThreshold ||
            (stageHeightEstimate < 560 && allRight.length >= 5);
        final leftCardGap = leftDense
            ? 7.0
            : (ultraSpacious ? 13.0 : (spacious ? 11.0 : 9.0));
        final rightCardGap = rightDense
            ? 7.0
            : (ultraSpacious ? 13.0 : (spacious ? 11.0 : 9.0));

        // 构造左栏卡片列表（支持已完成自动折叠与一键展开/收起）
        final leftItems = <Widget>[];
        if (visibleLeft.isEmpty && !calmFolded) {
          leftItems.add(
            const _DormantLanePlaceholder(
              title: '当前没有活跃会话',
              subtitle: '新的运行中任务会自动连入中枢',
            ),
          );
        } else {
          final liveCount = calmFolded ? visibleLeft.length : liveLeft.length;
          for (var i = 0; i < visibleLeft.length; i++) {
            final node = visibleLeft[i];
            if (canFoldCalm && _showCompletedGroup && i == liveCount) {
              if (leftItems.isNotEmpty) {
                leftItems.add(SizedBox(height: leftCardGap + 3));
              }
              leftItems.add(
                _CompletedGroupToggleStrip(
                  count: calmLeft.length,
                  onCollapse: () {
                    qingyaHapticSelection();
                    setState(() => _showCompletedGroup = false);
                    _scheduleMeasure();
                  },
                ),
              );
              leftItems.add(SizedBox(height: leftCardGap));
            } else if (leftItems.isNotEmpty) {
              leftItems.add(SizedBox(height: leftCardGap));
            }
            leftItems.add(
              KeyedSubtree(
                key: _keyFor(_leftKeys, node.id),
                child: _SessionFlowLeftCard(
                  node: node,
                  compact: !spacious,
                  dense: leftDense,
                  ultraSpacious: ultraSpacious,
                  highlighted: spotlight.focusLeft.contains(node.id),
                  dimmed: spotlight.hasSpotlight &&
                      !spotlight.focusLeft.contains(node.id),
                  onHoverChanged: (hover) {
                    final next = hover ? node.id : null;
                    if (_hoveredLeftId != next) {
                      setState(() => _hoveredLeftId = next);
                    }
                  },
                  onTap: () => widget.onSelectSession(node.session),
                ),
              ),
            );
          }
          if (calmFolded) {
            if (leftItems.isNotEmpty) {
              leftItems.add(SizedBox(height: leftCardGap));
            }
            final calmTokens =
                calmLeft.fold<int>(0, (acc, n) => acc + n.tokens);
            leftItems.add(
              KeyedSubtree(
                key: _keyFor(_leftKeys, _completedGroupKey),
                child: _CompletedGroupCard(
                  count: calmLeft.length,
                  totalTokens: calmTokens,
                  dense: leftDense,
                  highlighted: spotlight.focusLeft.contains(_completedGroupKey),
                  dimmed: spotlight.hasSpotlight &&
                      !spotlight.focusLeft.contains(_completedGroupKey),
                  onHoverChanged: (hover) {
                    final next = hover ? _completedGroupKey : null;
                    if (_hoveredLeftId != next) {
                      setState(() => _hoveredLeftId = next);
                    }
                  },
                  onTap: () {
                    qingyaHapticSelection();
                    setState(() => _showCompletedGroup = true);
                    _scheduleMeasure();
                  },
                ),
              ),
            );
          }
        }

        // 构造右栏目标卡片列表
        final rightItems = <Widget>[];
        if (allRight.isEmpty) {
          rightItems.add(
            const _DormantLanePlaceholder(
              title: '等待分流去向',
              subtitle: '有活跃任务时会自动聚合展示',
            ),
          );
        } else {
          for (var i = 0; i < allRight.length; i++) {
            final target = allRight[i];
            if (i > 0) rightItems.add(SizedBox(height: rightCardGap));
            rightItems.add(
              KeyedSubtree(
                key: _keyFor(_rightKeys, target.id),
                child: _SessionFlowRightCard(
                  target: target,
                  compact: !spacious,
                  dense: rightDense,
                  ultraSpacious: ultraSpacious,
                  pinned: _pinnedRightId == target.id,
                  highlighted: spotlight.focusRight.contains(target.id),
                  dimmed: spotlight.hasSpotlight &&
                      !spotlight.focusRight.contains(target.id),
                  onHoverChanged: (hover) {
                    final next = hover ? target.id : null;
                    if (_hoveredRightId != next) {
                      setState(() => _hoveredRightId = next);
                    }
                  },
                  onTap: () {
                    qingyaHapticSelection();
                    setState(() {
                      _pinnedRightId =
                          _pinnedRightId == target.id ? null : target.id;
                    });
                  },
                ),
              ),
            );
          }
        }

        final stageStack = NotificationListener<SizeChangedLayoutNotification>(
          onNotification: (_) {
            _scheduleMeasure();
            return false;
          },
          child: SizeChangedLayoutNotifier(
            child: Stack(
              key: _stageKey,
              clipBehavior: Clip.none,
              children: [
                // 1. 静态背景层：全幅渐隐微点阵 + 十字刻度 + 纵横光学轴（离屏缓存，滚动/动画零重绘）
                Positioned.fill(
                  child: RepaintBoundary(
                    child: CustomPaint(
                      painter: _SessionFlowBackdropPainter(
                        palette: c,
                        geometry: _geometry,
                        spacious: spacious,
                        ultraSpacious: ultraSpacious,
                      ),
                    ),
                  ),
                ),

                // 2. 动态连线与呼吸光环层：中枢分布式落点 + 滚动零延迟跟随 + 渐变光子彗尾
                Positioned.fill(
                  child: IgnorePointer(
                    child: RepaintBoundary(
                      child: CustomPaint(
                        painter: _SessionFlowCurvesPainter(
                          repaint: _dynamicRepaintListenable,
                          clock: _clock,
                          palette: c,
                          geometry: _geometry,
                          curveCache: _curveCache,
                          leftScrollCtrl: _leftScrollCtrl,
                          rightScrollCtrl: _rightScrollCtrl,
                          leftFadeNotifier: _leftFadeNotifier,
                          rightFadeNotifier: _rightFadeNotifier,
                          leftNodes: visibleLeft,
                          hasFoldedCalmGroup: calmFolded,
                          completedGroupKey: _completedGroupKey,
                          rightTargets: allRight,
                          focusLeftIds: spotlight.focusLeft,
                          focusRightIds: spotlight.focusRight,
                          hasSpotlight: spotlight.hasSpotlight,
                          isDormant: vm.hub.isDormant,
                          hasWorking: vm.hub.workingCount > 0,
                          hasConfirm: vm.hub.confirmCount > 0,
                          hasDone: vm.hub.doneCount > 0,
                          spacious: spacious,
                          ultraSpacious: ultraSpacious,
                        ),
                      ),
                    ),
                  ),
                ),

                // 3. 三栏开放式主内容层（一屏锁定时中枢永远居中，左右两栏独立轻滚）
                Positioned.fill(
                  child: lockedStage
                      ? Center(
                          child: SizedBox(
                            width: contentSpan,
                            height: double.infinity,
                            child: Padding(
                              padding: EdgeInsets.symmetric(
                                horizontal:
                                    ultraSpacious ? 12 : (spacious ? 6 : 2),
                                vertical: ultraSpacious ? 14 : 10,
                              ),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  SizedBox(
                                    width: leftWidth,
                                    child: _buildSideLane(
                                      viewportKey: _leftViewportKey,
                                      scrollViewKey: _leftScrollViewKey,
                                      controller: _leftScrollCtrl,
                                      fadeNotifier: _leftFadeNotifier,
                                      lockedStage: true,
                                      header: _FlowLaneHeader(
                                        label: '活跃会话',
                                        countText: '${allLeft.length} 条',
                                        accent: vm.hub.workingCount > 0
                                            ? _opticalLiveColor(c)
                                            : (vm.hub.confirmCount > 0
                                                ? c.working
                                                : (vm.hub.doneCount > 0
                                                    ? _opticalLiveColor(c)
                                                    : c.textTertiary)),
                                      ),
                                      headerGap: leftDense ? 8 : 10,
                                      items: leftItems,
                                    ),
                                  ),
                                  Expanded(
                                    child: Center(
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          KeyedSubtree(
                                            key: _hubKey,
                                            child: _SessionFlowHubCard(
                                              clock: _clock,
                                              metrics: vm.hub,
                                              width: hubWidth,
                                              spacious: spacious,
                                              ultraSpacious: ultraSpacious,
                                              sproutEnabled:
                                                  widget.sproutEnabled,
                                            ),
                                          ),
                                          const SizedBox(height: 10),
                                          SizedBox(
                                            height: 30,
                                            child: Center(
                                              child: AnimatedOpacity(
                                                duration: QingyaMotion.duration(
                                                  context,
                                                  QingyaMotion.fast,
                                                ),
                                                opacity:
                                                    spotlight.calloutText !=
                                                            null
                                                        ? 1.0
                                                        : 0.0,
                                                child: spotlight.calloutText !=
                                                        null
                                                    ? _HubCalloutPill(
                                                        text: spotlight
                                                            .calloutText!,
                                                        dotColor: spotlight
                                                                .calloutColor ??
                                                            _opticalLiveColor(c),
                                                        maxWidth: hubWidth + 24,
                                                      )
                                                    : const SizedBox.shrink(),
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  SizedBox(
                                    width: rightWidth,
                                    child: _buildSideLane(
                                      viewportKey: _rightViewportKey,
                                      scrollViewKey: _rightScrollViewKey,
                                      controller: _rightScrollCtrl,
                                      fadeNotifier: _rightFadeNotifier,
                                      lockedStage: true,
                                      header: _FlowLaneHeader(
                                        label: widget.targetMode.laneTitleZh,
                                        countText: '${allRight.length} 路',
                                        alignEnd: true,
                                        accent: allRight.any((t) => t.hasWorking)
                                            ? _opticalLiveColor(c)
                                            : (allRight.any(
                                                    (t) => t.hasConfirmOnly,
                                                  )
                                                ? c.working
                                                : (allRight.isNotEmpty
                                                    ? _opticalLiveColor(c)
                                                    : c.textTertiary)),
                                      ),
                                      headerGap: rightDense ? 8 : 10,
                                      items: rightItems,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        )
                      : const SizedBox.shrink(),
                ),
                if (!lockedStage)
                  ConstrainedBox(
                    constraints: BoxConstraints(minHeight: stageHeightEstimate),
                    child: Center(
                      child: SizedBox(
                        width: contentSpan,
                        child: Padding(
                          padding: EdgeInsets.symmetric(
                            horizontal: ultraSpacious ? 12 : (spacious ? 6 : 2),
                            vertical: ultraSpacious ? 24 : (spacious ? 18 : 12),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              SizedBox(
                                width: leftWidth,
                                child: _buildSideLane(
                                  viewportKey: _leftViewportKey,
                                  scrollViewKey: _leftScrollViewKey,
                                  controller: _leftScrollCtrl,
                                  fadeNotifier: _leftFadeNotifier,
                                  lockedStage: false,
                                  header: _FlowLaneHeader(
                                    label: '活跃会话',
                                    countText: '${allLeft.length} 条',
                                    accent: vm.hub.workingCount > 0
                                        ? _opticalLiveColor(c)
                                        : (vm.hub.confirmCount > 0
                                            ? c.working
                                            : (vm.hub.doneCount > 0
                                                ? _opticalLiveColor(c)
                                                : c.textTertiary)),
                                  ),
                                  headerGap: ultraSpacious ? 12 : 10,
                                  items: leftItems,
                                ),
                              ),
                              Expanded(
                                child: Center(
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      KeyedSubtree(
                                        key: _hubKey,
                                        child: _SessionFlowHubCard(
                                          clock: _clock,
                                          metrics: vm.hub,
                                          width: hubWidth,
                                          spacious: spacious,
                                          ultraSpacious: ultraSpacious,
                                          sproutEnabled: widget.sproutEnabled,
                                        ),
                                      ),
                                      const SizedBox(height: 10),
                                      SizedBox(
                                        height: 30,
                                        child: Center(
                                          child: AnimatedOpacity(
                                            duration: QingyaMotion.duration(
                                              context,
                                              QingyaMotion.fast,
                                            ),
                                            opacity:
                                                spotlight.calloutText != null
                                                    ? 1.0
                                                    : 0.0,
                                            child: spotlight.calloutText != null
                                                ? _HubCalloutPill(
                                                    text:
                                                        spotlight.calloutText!,
                                                    dotColor:
                                                        spotlight.calloutColor ??
                                                            _opticalLiveColor(c),
                                                    maxWidth: hubWidth + 24,
                                                  )
                                                : const SizedBox.shrink(),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              SizedBox(
                                width: rightWidth,
                                child: _buildSideLane(
                                  viewportKey: _rightViewportKey,
                                  scrollViewKey: _rightScrollViewKey,
                                  controller: _rightScrollCtrl,
                                  fadeNotifier: _rightFadeNotifier,
                                  lockedStage: false,
                                  header: _FlowLaneHeader(
                                    label: widget.targetMode.laneTitleZh,
                                    countText: '${allRight.length} 路',
                                    alignEnd: true,
                                    accent: allRight.any((t) => t.hasWorking)
                                        ? _opticalLiveColor(c)
                                        : (allRight.any(
                                                (t) => t.hasConfirmOnly,
                                              )
                                            ? c.working
                                            : (allRight.isNotEmpty
                                                ? _opticalLiveColor(c)
                                                : c.textTertiary)),
                                  ),
                                  headerGap: ultraSpacious ? 12 : 10,
                                  items: rightItems,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),

                // 4. 前景端口与中枢分布式汇流排层（滚动零延迟实时跟随 + 边缘柔隐）
                Positioned.fill(
                  child: IgnorePointer(
                    child: RepaintBoundary(
                      child: CustomPaint(
                        painter: _SessionFlowPortsPainter(
                          repaint: _dynamicRepaintListenable,
                          clock: _clock,
                          palette: c,
                          geometry: _geometry,
                          curveCache: _curveCache,
                          leftScrollCtrl: _leftScrollCtrl,
                          rightScrollCtrl: _rightScrollCtrl,
                          leftFadeNotifier: _leftFadeNotifier,
                          rightFadeNotifier: _rightFadeNotifier,
                          leftNodes: visibleLeft,
                          hasFoldedCalmGroup: calmFolded,
                          completedGroupKey: _completedGroupKey,
                          rightTargets: allRight,
                          focusLeftIds: spotlight.focusLeft,
                          focusRightIds: spotlight.focusRight,
                          hasSpotlight: spotlight.hasSpotlight,
                          isDormant: vm.hub.isDormant,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );

        return Column(
          mainAxisAlignment: lockedStage
              ? MainAxisAlignment.start
              : MainAxisAlignment.spaceBetween,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (lockedStage) Expanded(child: stageStack) else stageStack,

            // 5. 底部轻量语义图例与交互提示（贴底锚定，与中央画布跨度对齐）
            if (!vm.hub.isDormant)
              Center(
                child: SizedBox(
                  width: contentSpan,
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(
                      ultraSpacious ? 12 : 4,
                      6,
                      ultraSpacious ? 12 : 4,
                      2,
                    ),
                    child: _FlowLegendFooter(
                      pinnedTargetTitle: _pinnedRightId == null
                          ? null
                          : allRight
                              .where((t) => t.id == _pinnedRightId)
                              .map((t) => t.title)
                              .firstOrNull,
                      onClearPin: () => setState(() => _pinnedRightId = null),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _FlowLaneHeader extends StatelessWidget {
  const _FlowLaneHeader({
    required this.label,
    required this.countText,
    required this.accent,
    this.alignEnd = false,
  });

  final String label;
  final String countText;
  final Color accent;
  final bool alignEnd;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final titleWidget = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 5.5,
          height: 5.5,
          decoration: BoxDecoration(
            color: accent,
            shape: BoxShape.circle,
          ),
        ),
        const SizedBox(width: 6),
        Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: c.textSecondary,
            letterSpacing: 0.15,
          ),
        ),
      ],
    );
    final countPill = Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1.5),
      decoration: BoxDecoration(
        color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.78 : 0.92),
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
        border: Border.all(color: c.hairline, width: 0.7),
      ),
      child: Text(
        countText,
        style: qingyaMonoStyle(
          size: 10.5,
          weight: FontWeight.w500,
          color: c.textTertiary,
        ),
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 3),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: alignEnd
            ? [countPill, titleWidget]
            : [titleWidget, countPill],
      ),
    );
  }
}

class _DormantLanePlaceholder extends StatelessWidget {
  const _DormantLanePlaceholder({
    required this.title,
    required this.subtitle,
  });

  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      decoration: BoxDecoration(
        color: c.card.withValues(alpha: c.isDark ? 0.56 : 0.72),
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(
          color: c.hairline.withValues(alpha: 0.8),
          width: 0.8,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: c.textSecondary,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            subtitle,
            style: TextStyle(
              fontSize: 11.5,
              color: c.textTertiary,
              height: 1.35,
            ),
          ),
        ],
      ),
    );
  }
}

class _SessionFlowLeftCard extends StatelessWidget {
  const _SessionFlowLeftCard({
    required this.node,
    required this.highlighted,
    required this.dimmed,
    required this.onHoverChanged,
    required this.onTap,
    this.compact = false,
    this.dense = false,
    this.ultraSpacious = false,
  });

  final SessionFlowLeftNode node;
  final bool highlighted;
  final bool dimmed;
  final ValueChanged<bool> onHoverChanged;
  final VoidCallback onTap;
  final bool compact;
  final bool dense;
  final bool ultraSpacious;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final session = node.session;
    final isConfirm = node.isConfirm;
    final isWorking = node.isWorking;
    final liveColor = _opticalLiveColor(c);
    final accent = isConfirm
        ? c.working
        : (isWorking ? liveColor : c.textTertiary);
    final statusSoft = isConfirm
        ? c.workingSoft
        : (isWorking
            ? liveColor.withValues(alpha: c.isDark ? 0.13 : 0.10)
            : c.surfaceSubtle);
    final hasReason = isConfirm && session.attentionReason.trim().isNotEmpty;

    final baseBg = isConfirm
        ? Color.lerp(c.card, c.working, c.isDark ? 0.07 : 0.035)!
        : (highlighted
            ? (c.isDark ? c.cardElevated : c.card)
            : c.card.withValues(alpha: c.isDark ? 0.94 : 0.98));

    final borderColor = highlighted
        ? accent.withValues(alpha: c.isDark ? 0.56 : 0.45)
        : (isConfirm
            ? c.working.withValues(alpha: c.isDark ? 0.36 : 0.30)
            : c.hairline.withValues(alpha: c.isDark ? 0.72 : 0.82));

    final subTag = node.subagentCount > 0 ? ' · ${node.subagentCount}子' : '';
    final leftMeta = '${node.projectName}$subTag';

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => onHoverChanged(true),
      onExit: (_) => onHoverChanged(false),
      child: AnimatedOpacity(
        duration: QingyaMotion.duration(context, QingyaMotion.fast),
        opacity: dimmed ? 0.30 : 1.0,
        child: AnimatedContainer(
          duration: QingyaMotion.duration(context, QingyaMotion.fast),
          curve: QingyaMotion.enterCurve,
          decoration: BoxDecoration(
            color: baseBg,
            borderRadius: BorderRadius.circular(QingyaRadius.md),
            border: Border.all(
              color: borderColor,
              width: highlighted ? 1.15 : 0.85,
            ),
            boxShadow: highlighted ? c.cardHoverShadow : c.cardShadow,
          ),
          clipBehavior: Clip.antiAlias,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: onTap,
              hoverColor: c.surfaceSubtle.withValues(alpha: 0.25),
              child: Stack(
                children: [
                  if (c.isDark)
                    Positioned(
                      left: 0,
                      right: 0,
                      top: 0,
                      child: Container(height: 1, color: c.topHighlight),
                    ),
                  // 左侧极细语义状态竖条
                  Positioned(
                    left: 0,
                    top: dense ? 8 : 10,
                    bottom: dense ? 8 : 10,
                    child: Container(
                      width: 2.5,
                      decoration: BoxDecoration(
                        color: accent.withValues(
                          alpha: highlighted ? 0.95 : (node.isLive ? 0.80 : 0.38),
                        ),
                        borderRadius: const BorderRadius.horizontal(
                          right: Radius.circular(2),
                        ),
                      ),
                    ),
                  ),
                  Padding(
                    padding: dense
                        ? EdgeInsets.fromLTRB(
                            compact ? 10 : 12,
                            7.5,
                            compact ? 9 : 11,
                            7,
                          )
                        : EdgeInsets.fromLTRB(
                            ultraSpacious ? 15 : (compact ? 11 : 13),
                            ultraSpacious ? 12 : (compact ? 9 : 10),
                            ultraSpacious ? 14 : (compact ? 10 : 12),
                            ultraSpacious ? 11 : (compact ? 8 : 9),
                          ),
                    child: dense
                        ? Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              // 紧凑模式第一行：小图标 + 会话标题 + 微状态胶囊
                              Row(
                                children: [
                                  AgentIcon(
                                    agent: session.agent,
                                    size: 11.5,
                                    framed: true,
                                    frameSize: 19,
                                    borderRadius: 5,
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      session.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: compact ? 11.8 : 12.2,
                                        fontWeight: FontWeight.w600,
                                        color: c.textPrimary,
                                        height: 1.2,
                                        letterSpacing: -0.1,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 5.5,
                                      vertical: 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: statusSoft,
                                      borderRadius: BorderRadius.circular(
                                        QingyaRadius.pill,
                                      ),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        QingyaBreathingDot(
                                          color: accent,
                                          size: 4.5,
                                          breathing: node.isLive,
                                        ),
                                        const SizedBox(width: 3.5),
                                        Text(
                                          session.state.labelZh,
                                          style: TextStyle(
                                            fontSize: 9.8,
                                            fontWeight: FontWeight.w600,
                                            color: accent,
                                            height: 1.0,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4.5),
                              // 紧凑模式第二行：渠道·项目 + 速率与用量
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      hasReason
                                          ? session.attentionReason.trim()
                                          : '${agentDisplayName(session.agent)} · $leftMeta',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 10,
                                        fontWeight: hasReason
                                            ? FontWeight.w600
                                            : FontWeight.w400,
                                        color: hasReason
                                            ? c.working
                                            : c.textTertiary,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  if (isWorking &&
                                      node.tps != null &&
                                      node.tps! > 0) ...[
                                    Text(
                                      '${node.tps!.toStringAsFixed(0)} t/s',
                                      style: qingyaMonoStyle(
                                        size: 10,
                                        weight: FontWeight.w600,
                                        color: liveColor,
                                      ),
                                    ),
                                    if (node.tokens > 0)
                                      const SizedBox(width: 5),
                                  ],
                                  if (node.tokens > 0)
                                    Text(
                                      formatTokens(node.tokens),
                                      style: qingyaMonoStyle(
                                        size: 10,
                                        weight: FontWeight.w600,
                                        color: c.textSecondary,
                                      ),
                                    )
                                  else
                                    Text(
                                      formatDurationShort(session.startedAt),
                                      style: qingyaMonoStyle(
                                        size: 10,
                                        color: c.textTertiary,
                                      ),
                                    ),
                                ],
                              ),
                            ],
                          )
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              // 第一行：代理图标 + 名称 + 状态胶囊
                              Row(
                                children: [
                                  AgentIcon(
                                    agent: session.agent,
                                    size: 13,
                                    framed: true,
                                    frameSize: 21,
                                    borderRadius: 6,
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      agentDisplayName(session.agent),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w600,
                                        color: c.textSecondary,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6.5,
                                      vertical: 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: statusSoft,
                                      borderRadius: BorderRadius.circular(
                                        QingyaRadius.pill,
                                      ),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        QingyaBreathingDot(
                                          color: accent,
                                          size: 5,
                                          breathing: node.isLive,
                                        ),
                                        const SizedBox(width: 4),
                                        Text(
                                          session.state.labelZh,
                                          style: TextStyle(
                                            fontSize: 10.5,
                                            fontWeight: FontWeight.w600,
                                            color: accent,
                                            height: 1.0,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              // 第二行：会话标题
                              Text(
                                session.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: ultraSpacious
                                      ? 13.5
                                      : (compact ? 12.5 : 13),
                                  fontWeight: FontWeight.w600,
                                  color: c.textPrimary,
                                  height: 1.32,
                                  letterSpacing: -0.1,
                                ),
                              ),
                              if (hasReason) ...[
                                const SizedBox(height: 4),
                                Text(
                                  session.attentionReason.trim(),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    color: c.working,
                                  ),
                                ),
                              ],
                              const SizedBox(height: 6.5),
                              const QingyaDashedDivider(),
                              const SizedBox(height: 5.5),
                              // 第三行：项目/子会话 + 实时速率与用量
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      leftMeta,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        color: c.textTertiary,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  if (isWorking &&
                                      node.tps != null &&
                                      node.tps! > 0) ...[
                                    Text(
                                      '${node.tps!.toStringAsFixed(0)} t/s',
                                      style: qingyaMonoStyle(
                                        size: 10.5,
                                        weight: FontWeight.w600,
                                        color: liveColor,
                                      ),
                                    ),
                                    if (node.tokens > 0)
                                      const SizedBox(width: 6),
                                  ],
                                  if (node.tokens > 0)
                                    Text(
                                      formatTokens(node.tokens),
                                      style: qingyaMonoStyle(
                                        size: 10.5,
                                        weight: FontWeight.w600,
                                        color: c.textSecondary,
                                      ),
                                    )
                                  else
                                    Text(
                                      formatDurationShort(session.startedAt),
                                      style: qingyaMonoStyle(
                                        size: 10.5,
                                        color: c.textTertiary,
                                      ),
                                    ),
                                ],
                              ),
                            ],
                          ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 左栏底部折叠态「已完成」分组卡：聚焦实时通道，点击可内联展开全部已完成会话。
class _CompletedGroupCard extends StatelessWidget {
  const _CompletedGroupCard({
    required this.count,
    required this.totalTokens,
    required this.dense,
    required this.highlighted,
    required this.dimmed,
    required this.onHoverChanged,
    required this.onTap,
  });

  final int count;
  final int totalTokens;
  final bool dense;
  final bool highlighted;
  final bool dimmed;
  final ValueChanged<bool> onHoverChanged;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final borderColor = highlighted
        ? c.textSecondary.withValues(alpha: 0.45)
        : c.hairline.withValues(alpha: c.isDark ? 0.68 : 0.80);

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => onHoverChanged(true),
      onExit: (_) => onHoverChanged(false),
      child: AnimatedOpacity(
        duration: QingyaMotion.duration(context, QingyaMotion.fast),
        opacity: dimmed ? 0.30 : 1.0,
        child: Container(
          decoration: BoxDecoration(
            color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.56 : 0.78),
            borderRadius: BorderRadius.circular(QingyaRadius.md),
            border: Border.all(
              color: borderColor,
              width: highlighted ? 1.05 : 0.8,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: onTap,
              hoverColor: c.surfaceHover.withValues(alpha: 0.32),
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: dense ? 11 : 13,
                  vertical: dense ? 8 : 9.5,
                ),
                child: Row(
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: c.textTertiary.withValues(alpha: 0.72),
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        '已完成 · $count 条',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: dense ? 11.2 : 11.8,
                          fontWeight: FontWeight.w600,
                          color: c.textSecondary,
                        ),
                      ),
                    ),
                    if (totalTokens > 0) ...[
                      Text(
                        formatTokens(totalTokens),
                        style: qingyaMonoStyle(
                          size: 10.2,
                          color: c.textTertiary,
                        ),
                      ),
                      const SizedBox(width: 6),
                    ],
                    Icon(
                      Icons.expand_more_rounded,
                      size: 15,
                      color: c.textTertiary,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 已展开状态下的轻收起分隔条，方便一键折叠回「已完成」分组。
class _CompletedGroupToggleStrip extends StatelessWidget {
  const _CompletedGroupToggleStrip({
    required this.count,
    required this.onCollapse,
  });

  final int count;
  final VoidCallback onCollapse;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Row(
      children: [
        Expanded(
          child: Container(
            height: 0.75,
            color: c.hairline.withValues(alpha: 0.65),
          ),
        ),
        const SizedBox(width: 8),
        InkWell(
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
          onTap: onCollapse,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '已完成 · $count 条 · 收起',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w500,
                    color: c.textTertiary,
                  ),
                ),
                const SizedBox(width: 2),
                Icon(
                  Icons.expand_less_rounded,
                  size: 14,
                  color: c.textTertiary,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Container(
            height: 0.75,
            color: c.hairline.withValues(alpha: 0.65),
          ),
        ),
      ],
    );
  }
}

/// 中央「轻芽会话中枢」精密网关仪表卡：
/// - 深浅双主题中性建筑底座（深色曜石磨砂 / 浅色陶瓷柔光），彻底去除刺眼大面积荧光绿
/// - 顶部微光学细丝 + 呼吸频率条 + 内嵌式精密遥测舱，工作/待确认时呈现克制柔和的生命呼吸感
class _SessionFlowHubCard extends StatelessWidget {
  const _SessionFlowHubCard({
    required this.clock,
    required this.metrics,
    required this.width,
    required this.spacious,
    required this.ultraSpacious,
    required this.sproutEnabled,
  });

  final SessionFlowAnimationClock clock;
  final SessionFlowHubMetrics metrics;
  final double width;
  final bool spacious;
  final bool ultraSpacious;
  final bool sproutEnabled;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final dormant = metrics.isDormant;
    final hasWorking = metrics.workingCount > 0;
    final hasConfirm = metrics.confirmCount > 0;
    final isLive = !dormant && (hasWorking || hasConfirm);

    final liveColor = _opticalLiveColor(c);
    final signalAccent = dormant
        ? c.textTertiary
        : (hasWorking
            ? liveColor
            : (hasConfirm ? c.working : liveColor));
    final radius = ultraSpacious ? 20.0 : 18.0;
    final metricFontSize = ultraSpacious ? 12.0 : 11.5;

    final wellBg = c.isDark
        ? Color.lerp(c.canvas, c.card, 0.36)!.withValues(alpha: 0.86)
        : c.surfaceSubtle.withValues(alpha: 0.66);
    final wellBorder = c.hairline.withValues(alpha: c.isDark ? 0.58 : 0.72);
    final rowDivider = c.hairline.withValues(alpha: c.isDark ? 0.44 : 0.60);

    return Container(
      width: width,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        boxShadow: [
          ...c.selectedShadow,
          BoxShadow(
            color: c.isDark
                ? Colors.black.withValues(alpha: 0.42)
                : c.shadowStrong.withValues(alpha: 0.55),
            blurRadius: ultraSpacious ? 34 : 26,
            spreadRadius: -8,
            offset: const Offset(0, 12),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: Stack(
          children: [
            // 1. 精密金属/陶瓷底座与呼吸顶部光学细丝（纯 Canvas 重绘，零 Widget 重建）
            Positioned.fill(
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: _HubChassisPainter(
                    clock: clock,
                    palette: c,
                    accent: signalAccent,
                    radius: radius,
                    dormant: dormant,
                    breathing: isLive,
                  ),
                ),
              ),
            ),
            // 2. 核心内容排版层
            Padding(
              padding: EdgeInsets.fromLTRB(
                ultraSpacious ? 22 : (spacious ? 18 : 14),
                ultraSpacious ? 20 : (spacious ? 17 : 14),
                ultraSpacious ? 22 : (spacious ? 18 : 14),
                ultraSpacious ? 18 : (spacious ? 15 : 13),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // 顶栏：轻芽微标 + 中枢标题 + 克制磨砂状态胶囊
                  Row(
                    children: [
                      QingyaBrandMark(
                        size: ultraSpacious ? 23 : 21,
                        monochrome: dormant,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '轻芽会话中枢',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize:
                                ultraSpacious ? 13.5 : (spacious ? 13 : 12.5),
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
                            letterSpacing: -0.15,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      if (sproutEnabled)
                        _HubSproutChip(
                          stage: metrics.sproutStage,
                          dormant: dormant,
                          breathing: isLive,
                          accent: signalAccent,
                        )
                      else
                        _HubStatePill(
                          label: dormant
                              ? '静息'
                              : (hasWorking
                                  ? '运行中'
                                  : (hasConfirm ? '待确认' : '已完成')),
                          accent: signalAccent,
                          breathing: isLive,
                        ),
                    ],
                  ),
                  SizedBox(height: ultraSpacious ? 17 : (spacious ? 14 : 11)),

                  // 核心 KPI 读数（支持平滑数值过渡，静息/精简动效直出）
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      Flexible(
                        child: _AnimatedHeroValue(
                          value: metrics.heroValue,
                          style: qingyaMonoStyle(
                            size: ultraSpacious ? 35 : (spacious ? 30 : 25),
                            weight: FontWeight.w700,
                            color: dormant ? c.textTertiary : c.textPrimary,
                            letterSpacing: -0.95,
                            height: 1.05,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        metrics.heroUnit,
                        style: qingyaMonoStyle(
                          size: ultraSpacious ? 12.5 : 11.5,
                          weight: FontWeight.w500,
                          color: c.textTertiary,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          metrics.heroLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: ultraSpacious ? 11.5 : 11,
                            color: c.textTertiary,
                          ),
                        ),
                      ),
                      if (metrics.heroRightNote.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        Text(
                          metrics.heroRightNote,
                          style: qingyaMonoStyle(
                            size: ultraSpacious ? 11 : 10.5,
                            color: c.textSecondary.withValues(alpha: 0.82),
                          ),
                        ),
                      ],
                    ],
                  ),
                  SizedBox(height: ultraSpacious ? 12 : (spacious ? 10 : 8)),

                  // 精密呼吸节律细条（工作态柔光流转 / 待确认暖琥珀微息 / 静息极细中性轨）
                  SizedBox(
                    height: 3.0,
                    child: RepaintBoundary(
                      child: CustomPaint(
                        painter: _HubCadenceBarPainter(
                          clock: clock,
                          palette: c,
                          accent: signalAccent,
                          hasWorking: hasWorking,
                          hasConfirm: hasConfirm,
                          dormant: dormant,
                        ),
                      ),
                    ),
                  ),
                  SizedBox(height: ultraSpacious ? 13 : (spacious ? 11 : 9)),

                  // 内嵌式精密遥测舱（收敛色彩噪音，数字以高对比中性色为主，状态点承载语义）
                  Container(
                    padding: EdgeInsets.symmetric(
                      horizontal: ultraSpacious ? 12 : 10,
                      vertical: ultraSpacious ? 10 : 8.5,
                    ),
                    decoration: BoxDecoration(
                      color: wellBg,
                      borderRadius: BorderRadius.circular(11),
                      border: Border.all(color: wellBorder, width: 0.75),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _HubMetricRow(
                          label: '并发流',
                          fontSize: metricFontSize,
                          valueWidget: dormant
                              ? Text(
                                  '0 活跃',
                                  style: qingyaMonoStyle(
                                    size: metricFontSize,
                                    color: c.textTertiary,
                                  ),
                                )
                              : (metrics.workingCount == 0 &&
                                      metrics.confirmCount == 0 &&
                                      metrics.doneCount > 0)
                                  ? Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        _HubMetricDot(color: liveColor),
                                        const SizedBox(width: 5),
                                        Text(
                                          '${metrics.doneCount}',
                                          style: qingyaMonoStyle(
                                            size: metricFontSize + 0.5,
                                            weight: FontWeight.w700,
                                            color: c.textPrimary,
                                          ),
                                        ),
                                        Text(
                                          ' 已完成',
                                          style: TextStyle(
                                            fontSize: metricFontSize - 0.5,
                                            color: c.textSecondary,
                                          ),
                                        ),
                                      ],
                                    )
                                  : Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        if (metrics.workingCount > 0) ...[
                                          _HubMetricDot(color: liveColor),
                                          const SizedBox(width: 4.5),
                                        ],
                                        Text(
                                          '${metrics.workingCount}',
                                          style: qingyaMonoStyle(
                                            size: metricFontSize + 0.5,
                                            weight: FontWeight.w700,
                                            color: metrics.workingCount > 0
                                                ? c.textPrimary
                                                : c.textTertiary,
                                          ),
                                        ),
                                        Text(
                                          ' 活跃',
                                          style: TextStyle(
                                            fontSize: metricFontSize - 0.5,
                                            color: c.textSecondary,
                                          ),
                                        ),
                                        Text(
                                          ' / ',
                                          style: TextStyle(
                                            fontSize: metricFontSize - 0.5,
                                            color: c.textTertiary,
                                          ),
                                        ),
                                        Text(
                                          '${metrics.confirmCount}',
                                          style: qingyaMonoStyle(
                                            size: metricFontSize + 0.5,
                                            weight: FontWeight.w700,
                                            color: metrics.confirmCount > 0
                                                ? c.working
                                                : c.textTertiary,
                                          ),
                                        ),
                                        Text(
                                          ' 待确认',
                                          style: TextStyle(
                                            fontSize: metricFontSize - 0.5,
                                            color: c.textSecondary,
                                          ),
                                        ),
                                      ],
                                    ),
                        ),
                        Padding(
                          padding: EdgeInsets.symmetric(
                            vertical: ultraSpacious ? 7.5 : 6.5,
                          ),
                          child: Divider(
                            height: 1,
                            thickness: 0.6,
                            color: rowDivider,
                          ),
                        ),
                        if (metrics.avgCacheHitRate != null)
                          _HubMetricRow(
                            label: '缓存命中',
                            fontSize: metricFontSize,
                            valueWidget: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _HubMetricDot(
                                  color: c.cacheRateColor(
                                    metrics.avgCacheHitRate,
                                  ),
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  formatPercent(metrics.avgCacheHitRate),
                                  style: qingyaMonoStyle(
                                    size: metricFontSize + 0.5,
                                    weight: FontWeight.w600,
                                    color: c.textPrimary,
                                  ),
                                ),
                                Text(
                                  ' 平均',
                                  style: TextStyle(
                                    fontSize: metricFontSize - 0.5,
                                    color: c.textTertiary,
                                  ),
                                ),
                              ],
                            ),
                          )
                        else
                          _HubMetricRow(
                            label: '覆盖范围',
                            fontSize: metricFontSize,
                            valueWidget: Text(
                              dormant
                                  ? '--'
                                  : '${metrics.machineCount} 设备 · ${metrics.projectCount} 项目',
                              style: qingyaMonoStyle(
                                size: metricFontSize,
                                weight: FontWeight.w600,
                                color:
                                    dormant ? c.textTertiary : c.textPrimary,
                              ),
                            ),
                          ),
                        Padding(
                          padding: EdgeInsets.symmetric(
                            vertical: ultraSpacious ? 7.5 : 6.5,
                          ),
                          child: Divider(
                            height: 1,
                            thickness: 0.6,
                            color: rowDivider,
                          ),
                        ),
                        _HubMetricRow(
                          label: '平均首字',
                          fontSize: metricFontSize,
                          valueWidget: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (!dormant &&
                                  metrics.avgTtftMs != null &&
                                  metrics.avgTtftMs! > 0) ...[
                                _HubMetricDot(
                                  color: c.ttftColor(metrics.avgTtftMs),
                                ),
                                const SizedBox(width: 5),
                              ],
                              Text(
                                dormant ? '--' : formatTtftMs(metrics.avgTtftMs),
                                style: qingyaMonoStyle(
                                  size: metricFontSize + 0.5,
                                  weight: FontWeight.w600,
                                  color: dormant
                                      ? c.textTertiary
                                      : ((metrics.avgTtftMs ?? 0) >= 5000
                                          ? c.ttftColor(metrics.avgTtftMs)
                                          : c.textPrimary),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HubMetricDot extends StatelessWidget {
  const _HubMetricDot({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 5,
      height: 5,
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
      ),
    );
  }
}

/// 精密中枢卡底座绘制器：
/// 中性曜石/陶瓷渐变底 + 顶部 studio 镜面高光边 + 居中呼吸微光细丝。
class _HubChassisPainter extends CustomPainter {
  const _HubChassisPainter({
    required this.clock,
    required this.palette,
    required this.accent,
    required this.radius,
    required this.dormant,
    required this.breathing,
  }) : super(repaint: clock);

  final SessionFlowAnimationClock clock;
  final QingyaPalette palette;
  final Color accent;
  final double radius;
  final bool dormant;
  final bool breathing;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final rrect = RRect.fromRectAndRadius(rect, Radius.circular(radius));
    final breath = breathing ? clock.breath : 0.28;

    // 1. 中性建筑材质底座（拒绝绿雾铺底）
    final topSurface = palette.isDark
        ? Color.lerp(palette.cardElevated, palette.card, 0.52)!
        : palette.card;
    final bottomSurface = palette.isDark
        ? Color.lerp(palette.card, palette.canvas, 0.52)!
        : Color.lerp(palette.card, palette.scaffold, 0.52)!;
    canvas.drawRRect(
      rrect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [topSurface, bottomSurface],
        ).createShader(rect),
    );

    // 2. 顶部极轻的局部呼吸受光反射（仅聚拢在顶缘 38% 区域，克制透气）
    if (!dormant) {
      final sheenAlpha = palette.isDark
          ? (0.022 + 0.032 * breath)
          : (0.018 + 0.024 * breath);
      final lightCenter = Offset(size.width * 0.5, 0);
      final lightRadius = size.width * (0.58 + 0.08 * breath);
      canvas.drawRRect(
        rrect,
        Paint()
          ..shader = RadialGradient(
            center: Alignment.topCenter,
            radius: 0.95,
            colors: [
              accent.withValues(alpha: sheenAlpha),
              accent.withValues(alpha: sheenAlpha * 0.22),
              Colors.transparent,
            ],
            stops: const [0.0, 0.42, 1.0],
          ).createShader(
            Rect.fromCircle(center: lightCenter, radius: lightRadius),
          ),
      );
    }

    // 3. 外圈 1px 金属镜面渐变发丝边（顶部微亮受光，两侧与底边柔和收敛）
    final borderRRect = rrect.deflate(0.5);
    final topRim = palette.isDark
        ? Colors.white.withValues(alpha: dormant ? 0.09 : 0.16 + 0.04 * breath)
        : palette.textPrimary.withValues(alpha: dormant ? 0.09 : 0.13);
    final midRim = palette.hairline.withValues(alpha: palette.isDark ? 0.92 : 0.95);
    final bottomRim = palette.hairline.withValues(alpha: palette.isDark ? 0.55 : 0.72);
    canvas.drawRRect(
      borderRRect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [topRim, midRim, bottomRim],
          stops: const [0.0, 0.35, 1.0],
        ).createShader(rect),
    );

    // 4. 顶部居中 1.5px 光学呼吸细丝（唯一主状态光带，随呼吸柔和明暗舒展）
    if (!dormant) {
      final filamentHalfW = size.width * (0.19 + 0.06 * breath);
      final cx = size.width * 0.5;
      const y = 0.85;
      final filStart = Offset(cx - filamentHalfW, y);
      final filEnd = Offset(cx + filamentHalfW, y);
      final peakAlpha = palette.isDark
          ? (0.42 + 0.44 * breath)
          : (0.36 + 0.38 * breath);
      canvas.drawLine(
        filStart,
        filEnd,
        Paint()
          ..strokeWidth = 1.65
          ..strokeCap = StrokeCap.round
          ..shader = ui.Gradient.linear(
            filStart,
            filEnd,
            [
              accent.withValues(alpha: 0.0),
              accent.withValues(alpha: peakAlpha),
              accent.withValues(alpha: 0.0),
            ],
            const [0.0, 0.5, 1.0],
          ),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _HubChassisPainter oldDelegate) {
    return oldDelegate.palette != palette ||
        oldDelegate.accent != accent ||
        oldDelegate.radius != radius ||
        oldDelegate.dormant != dormant ||
        oldDelegate.breathing != breathing;
  }
}

/// 中枢 KPI 下方 3px 精密节律微光条：实时工作中呈现平静流转的呼吸光带。
class _HubCadenceBarPainter extends CustomPainter {
  const _HubCadenceBarPainter({
    required this.clock,
    required this.palette,
    required this.accent,
    required this.hasWorking,
    required this.hasConfirm,
    required this.dormant,
  }) : super(repaint: clock);

  final SessionFlowAnimationClock clock;
  final QingyaPalette palette;
  final Color accent;
  final bool hasWorking;
  final bool hasConfirm;
  final bool dormant;

  @override
  void paint(Canvas canvas, Size size) {
    final r = Radius.circular(size.height / 2);
    final trackRect = RRect.fromRectAndRadius(Offset.zero & size, r);
    final trackColor = palette.isDark
        ? Colors.white.withValues(alpha: 0.065)
        : palette.textPrimary.withValues(alpha: 0.065);
    canvas.drawRRect(trackRect, Paint()..color = trackColor);

    if (dormant) return;

    canvas.save();
    canvas.clipRRect(trackRect);

    final breath = clock.breath;
    if (hasWorking) {
      // 平滑往复扫光（余弦相位，在轨道内柔和呼吸流动，零折返生硬感）
      final sweepCenter = size.width * (0.16 + 0.68 * breath);
      final halfSpan = size.width * 0.28;
      final p0 = Offset(sweepCenter - halfSpan, size.height / 2);
      final p1 = Offset(sweepCenter + halfSpan, size.height / 2);
      final bright = _opticalLiveBright(palette);
      canvas.drawRect(
        Offset.zero & size,
        Paint()
          ..shader = ui.Gradient.linear(
            p0,
            p1,
            [
              accent.withValues(alpha: 0.0),
              accent.withValues(alpha: palette.isDark ? 0.55 : 0.48),
              bright.withValues(alpha: palette.isDark ? 0.88 : 0.78),
              accent.withValues(alpha: palette.isDark ? 0.55 : 0.48),
              accent.withValues(alpha: 0.0),
            ],
            const [0.0, 0.28, 0.5, 0.72, 1.0],
          ),
      );
    } else if (hasConfirm) {
      final alpha = 0.24 + 0.42 * breath;
      final halfSpan = size.width * (0.24 + 0.10 * breath);
      final cx = size.width * 0.5;
      final p0 = Offset(cx - halfSpan, size.height / 2);
      final p1 = Offset(cx + halfSpan, size.height / 2);
      canvas.drawRect(
        Offset.zero & size,
        Paint()
          ..shader = ui.Gradient.linear(
            p0,
            p1,
            [
              palette.working.withValues(alpha: 0.0),
              palette.working.withValues(alpha: alpha),
              palette.working.withValues(alpha: 0.0),
            ],
            const [0.0, 0.5, 1.0],
          ),
      );
    } else {
      // 仅已完成：居中极克制静止刻度段
      final barW = size.width * 0.22;
      final x = (size.width - barW) * 0.5;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x, 0, barW, size.height),
          r,
        ),
        Paint()..color = accent.withValues(alpha: 0.34),
      );
    }

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _HubCadenceBarPainter oldDelegate) {
    return oldDelegate.palette != palette ||
        oldDelegate.accent != accent ||
        oldDelegate.hasWorking != hasWorking ||
        oldDelegate.hasConfirm != hasConfirm ||
        oldDelegate.dormant != dormant;
  }
}

/// 平滑过渡的中枢 KPI 主数字：当定时刷新带来 TPS/Token 变化时自然缓动衔接；精简动效下直出。
class _AnimatedHeroValue extends StatelessWidget {
  const _AnimatedHeroValue({
    required this.value,
    required this.style,
  });

  final String value;
  final TextStyle style;

  static ({double numVal, String suffix, int decimals})? _parse(String raw) {
    final trimmed = raw.trim();
    final match = RegExp(r'^(\d+(?:\.\d+)?)([kMB]?)$').firstMatch(trimmed);
    if (match == null) return null;
    final numStr = match.group(1)!;
    final parsed = double.tryParse(numStr);
    if (parsed == null) return null;
    final dotIdx = numStr.indexOf('.');
    final decimals = dotIdx >= 0 ? (numStr.length - dotIdx - 1) : 0;
    return (numVal: parsed, suffix: match.group(2) ?? '', decimals: decimals);
  }

  static String _formatAnimated(double v, int decimals, String suffix) {
    if (decimals <= 0) return '${v.round()}$suffix';
    var s = v.toStringAsFixed(decimals);
    if (s.endsWith('.0')) s = s.substring(0, s.length - 2);
    return '$s$suffix';
  }

  @override
  Widget build(BuildContext context) {
    final reduced = QingyaMotion.isReduced(context);
    final parsed = _parse(value);
    if (reduced || parsed == null) {
      return Text(
        value,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style,
      );
    }
    return TweenAnimationBuilder<double>(
      key: ValueKey('hero_${parsed.suffix}'),
      tween: Tween<double>(end: parsed.numVal),
      duration: QingyaMotion.emphasis,
      curve: QingyaMotion.enterCurve,
      builder: (context, animated, _) {
        final display = (animated - parsed.numVal).abs() < 0.005
            ? value
            : _formatAnimated(animated, parsed.decimals, parsed.suffix);
        return Text(
          display,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: style,
        );
      },
    );
  }
}

class _HubStatePill extends StatelessWidget {
  const _HubStatePill({
    required this.label,
    required this.accent,
    required this.breathing,
  });

  final String label;
  final Color accent;
  final bool breathing;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(
        color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.66 : 0.88),
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
        border: Border.all(
          color: c.hairline.withValues(alpha: c.isDark ? 0.72 : 0.85),
          width: 0.7,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          QingyaBreathingDot(
            color: accent,
            size: 5.5,
            breathing: breathing,
          ),
          const SizedBox(width: 4.5),
          Text(
            label,
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              color: c.textSecondary,
              height: 1.0,
            ),
          ),
        ],
      ),
    );
  }
}

class _HubMetricRow extends StatelessWidget {
  const _HubMetricRow({
    required this.label,
    required this.valueWidget,
    this.fontSize = 11.5,
  });

  final String label;
  final Widget valueWidget;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: fontSize,
            color: c.textTertiary,
          ),
        ),
        Flexible(
          child: Align(
            alignment: Alignment.centerRight,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: valueWidget,
            ),
          ),
        ),
      ],
    );
  }
}

class _HubSproutChip extends StatelessWidget {
  const _HubSproutChip({
    required this.stage,
    required this.dormant,
    required this.breathing,
    required this.accent,
  });

  final SproutStage stage;
  final bool dormant;
  final bool breathing;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final leafColor = dormant ? c.textTertiary : accent;
    return Tooltip(
      message: '今日轻芽阶段：${stage.shortTag}',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
        decoration: BoxDecoration(
          color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.66 : 0.88),
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
          border: Border.all(
            color: c.hairline.withValues(alpha: c.isDark ? 0.72 : 0.85),
            width: 0.7,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            QingyaBreathingDot(
              color: leafColor,
              size: 5,
              breathing: breathing,
            ),
            const SizedBox(width: 4.5),
            CustomPaint(
              size: const Size(10, 10),
              painter: _MiniSproutLeafPainter(color: leafColor),
            ),
            const SizedBox(width: 3.5),
            Text(
              dormant ? '静息' : stage.labelZh,
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w600,
                color: dormant ? c.textTertiary : c.textSecondary,
                height: 1.0,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MiniSproutLeafPainter extends CustomPainter {
  const _MiniSproutLeafPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final stemPaint = Paint()
      ..color = color
      ..strokeWidth = 1.35
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(Offset(w * 0.5, h * 0.92), Offset(w * 0.5, h * 0.48), stemPaint);

    final rightLeaf = Path()
      ..moveTo(w * 0.5, h * 0.55)
      ..quadraticBezierTo(w * 0.55, h * 0.14, w * 0.94, h * 0.16)
      ..quadraticBezierTo(w * 0.88, h * 0.55, w * 0.5, h * 0.55)
      ..close();
    canvas.drawPath(rightLeaf, Paint()..color = color);

    final leftLeaf = Path()
      ..moveTo(w * 0.5, h * 0.66)
      ..quadraticBezierTo(w * 0.42, h * 0.30, w * 0.08, h * 0.32)
      ..quadraticBezierTo(w * 0.14, h * 0.66, w * 0.5, h * 0.66)
      ..close();
    canvas.drawPath(leftLeaf, Paint()..color = color.withValues(alpha: 0.62));
  }

  @override
  bool shouldRepaint(covariant _MiniSproutLeafPainter oldDelegate) =>
      oldDelegate.color != color;
}

class _HubCalloutPill extends StatelessWidget {
  const _HubCalloutPill({
    required this.text,
    required this.dotColor,
    required this.maxWidth,
  });

  final String text;
  final Color dotColor;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      constraints: BoxConstraints(maxWidth: maxWidth),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: c.card.withValues(alpha: c.isDark ? 0.94 : 0.98),
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
        border: Border.all(
          color: dotColor.withValues(alpha: 0.42),
          width: 0.85,
        ),
        boxShadow: c.cardShadow,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 5.5,
            height: 5.5,
            decoration: BoxDecoration(
              color: dotColor,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: qingyaMonoStyle(
                size: 10.5,
                weight: FontWeight.w600,
                color: c.textPrimary,
                tabular: false,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SessionFlowRightCard extends StatelessWidget {
  const _SessionFlowRightCard({
    required this.target,
    required this.highlighted,
    required this.dimmed,
    required this.pinned,
    required this.onHoverChanged,
    required this.onTap,
    this.compact = false,
    this.dense = false,
    this.ultraSpacious = false,
  });

  final SessionFlowTargetNode target;
  final bool highlighted;
  final bool dimmed;
  final bool pinned;
  final ValueChanged<bool> onHoverChanged;
  final VoidCallback onTap;
  final bool compact;
  final bool dense;
  final bool ultraSpacious;

  Widget _buildLeadingIcon(QingyaPalette c) {
    final box = dense ? 19.0 : 22.0;
    final iconSize = dense ? 11.5 : 13.0;
    final radius = dense ? 5.0 : 6.0;
    switch (target.mode) {
      case SessionFlowTargetMode.model:
        if (target.isAgentFallback) {
          return AgentIcon(
            agent: target.agentHint,
            size: iconSize,
            framed: true,
            frameSize: box,
            borderRadius: radius,
          );
        }
        return ModelIcon(
          model: target.title,
          size: iconSize,
          framed: true,
          frameSize: box,
          borderRadius: radius,
        );
      case SessionFlowTargetMode.project:
        return Container(
          width: box,
          height: box,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: c.doneSoft,
            borderRadius: BorderRadius.circular(radius),
            border: Border.all(
              color: c.done.withValues(alpha: 0.25),
              width: 0.7,
            ),
          ),
          child: Icon(Icons.folder_outlined, size: iconSize, color: c.done),
        );
      case SessionFlowTargetMode.machine:
        final icon = switch (target.platformHint.toLowerCase()) {
          'darwin' || 'macos' => Icons.laptop_mac_rounded,
          'windows' || 'win32' => Icons.desktop_windows_rounded,
          'linux' => Icons.dns_rounded,
          _ => Icons.computer_rounded,
        };
        final fg = target.machineOnline ? c.primary : c.textTertiary;
        return Container(
          width: box,
          height: box,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: fg.withValues(alpha: c.isDark ? 0.16 : 0.10),
            borderRadius: BorderRadius.circular(radius),
            border: Border.all(
              color: fg.withValues(alpha: 0.24),
              width: 0.7,
            ),
          ),
          child: Icon(icon, size: iconSize, color: fg),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final liveColor = _opticalLiveColor(c);
    final hasQuota = target.quotaRemainingPct != null;
    final progressRatio = hasQuota
        ? (target.quotaRemainingPct! / 100.0).clamp(0.0, 1.0)
        : target.shareRatio.clamp(0.0, 1.0);
    final Color barColor;
    final String rightLabel;

    if (target.quotaRateLimited) {
      barColor = c.confirm;
      rightLabel = '已限流';
    } else if (hasQuota) {
      final rem = target.quotaRemainingPct!;
      barColor = rem < 20 ? c.confirm : (rem < 55 ? c.working : liveColor);
      rightLabel = '余 ${rem.round()}%';
    } else {
      barColor = target.hasWorking
          ? liveColor
          : (target.hasConfirmOnly ? c.working : c.primary);
      rightLabel = '占 ${(target.shareRatio * 100).round()}%';
    }

    final borderAccent = pinned || highlighted
        ? (target.hasWorking
            ? liveColor
            : (target.hasConfirmOnly ? c.working : c.primary))
        : null;

    final leftSub = [
      if (target.totalTokens > 0) formatTokens(target.totalTokens),
      if (target.avgTps > 0) '${target.avgTps.toStringAsFixed(0)} t/s',
      if (target.totalTokens == 0 && target.mode == SessionFlowTargetMode.machine)
        platformDisplayName(target.platformHint),
      if (target.totalTokens == 0 && target.isAgentFallback) '代理渠道',
    ].join(' · ');

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => onHoverChanged(true),
      onExit: (_) => onHoverChanged(false),
      child: AnimatedOpacity(
        duration: QingyaMotion.duration(context, QingyaMotion.fast),
        opacity: dimmed ? 0.30 : 1.0,
        child: AnimatedContainer(
          duration: QingyaMotion.duration(context, QingyaMotion.fast),
          curve: QingyaMotion.enterCurve,
          decoration: BoxDecoration(
            color: highlighted || pinned
                ? (c.isDark ? c.cardElevated : c.card)
                : c.card.withValues(alpha: c.isDark ? 0.94 : 0.98),
            borderRadius: BorderRadius.circular(QingyaRadius.md),
            border: Border.all(
              color: borderAccent?.withValues(alpha: c.isDark ? 0.56 : 0.45) ??
                  c.hairline.withValues(alpha: c.isDark ? 0.72 : 0.82),
              width: (highlighted || pinned) ? 1.15 : 0.85,
            ),
            boxShadow: highlighted || pinned ? c.cardHoverShadow : c.cardShadow,
          ),
          clipBehavior: Clip.antiAlias,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: onTap,
              hoverColor: c.surfaceSubtle.withValues(alpha: 0.25),
              child: Stack(
                children: [
                  if (c.isDark)
                    Positioned(
                      left: 0,
                      right: 0,
                      top: 0,
                      child: Container(height: 1, color: c.topHighlight),
                    ),
                  Padding(
                    padding: dense
                        ? EdgeInsets.fromLTRB(
                            compact ? 9 : 11,
                            7.5,
                            compact ? 9 : 11,
                            7,
                          )
                        : EdgeInsets.fromLTRB(
                            ultraSpacious ? 14 : (compact ? 10 : 12),
                            ultraSpacious ? 12 : (compact ? 9 : 10),
                            ultraSpacious ? 14 : (compact ? 10 : 12),
                            ultraSpacious ? 11 : (compact ? 8 : 9),
                          ),
                    child: dense
                        ? Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Row(
                                children: [
                                  _buildLeadingIcon(c),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      target.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: compact ? 11.4 : 11.8,
                                        fontWeight: FontWeight.w600,
                                        color: c.textPrimary,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 5),
                                  if (target.totalTokens > 0) ...[
                                    Text(
                                      formatTokens(target.totalTokens),
                                      style: qingyaMonoStyle(
                                        size: 10,
                                        color: c.textTertiary,
                                      ),
                                    ),
                                    const SizedBox(width: 5),
                                  ],
                                  Text(
                                    rightLabel,
                                    style: qingyaMonoStyle(
                                      size: 10,
                                      weight: FontWeight.w600,
                                      color: barColor,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 5),
                              QingyaProgressBar(
                                value: progressRatio,
                                color: barColor,
                                trackColor: c.isDark
                                    ? Colors.white.withValues(alpha: 0.08)
                                    : c.surfaceSubtle,
                                height: 3.0,
                                animateFromZero: false,
                                minVisibleFraction: 0.04,
                              ),
                            ],
                          )
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Row(
                                children: [
                                  _buildLeadingIcon(c),
                                  const SizedBox(width: 7),
                                  Expanded(
                                    child: Text(
                                      target.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: ultraSpacious
                                            ? 13
                                            : (compact ? 11.8 : 12.2),
                                        fontWeight: FontWeight.w600,
                                        color: c.textPrimary,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    '${target.sessionCount} 会话',
                                    style: qingyaMonoStyle(
                                      size: 10.5,
                                      color: c.textTertiary,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      leftSub.isNotEmpty ? leftSub : '实时聚合中',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: qingyaMonoStyle(
                                        size: 10.5,
                                        color: c.textSecondary,
                                        tabular: false,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    rightLabel,
                                    style: qingyaMonoStyle(
                                      size: 10.5,
                                      weight: FontWeight.w600,
                                      color: barColor,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              // 极细 3.5px 额度 / 占比进度条（实时数据变化时顺滑插值过渡）
                              QingyaProgressBar(
                                value: progressRatio,
                                color: barColor,
                                trackColor: c.isDark
                                    ? Colors.white.withValues(alpha: 0.08)
                                    : c.surfaceSubtle,
                                height: 3.5,
                                animateFromZero: false,
                                minVisibleFraction: 0.04,
                              ),
                            ],
                          ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FlowLegendFooter extends StatelessWidget {
  const _FlowLegendFooter({
    required this.pinnedTargetTitle,
    required this.onClearPin,
  });

  final String? pinnedTargetTitle;
  final VoidCallback onClearPin;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final liveColor = _opticalLiveColor(c);
    final liveBright = _opticalLiveBright(c);
    return Row(
      children: [
        Expanded(
          child: Wrap(
            spacing: 14,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 18,
                    height: 2.2,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(2),
                      gradient: LinearGradient(
                        colors: [
                          liveColor.withValues(alpha: 0.08),
                          liveColor.withValues(alpha: 0.75),
                          liveBright,
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '工作中（实时流光）',
                    style: TextStyle(fontSize: 11, color: c.textTertiary),
                  ),
                ],
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 15,
                    height: 2,
                    child: CustomPaint(
                      painter: _MiniDashLegendPainter(color: c.working),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '待确认（虚线等待）',
                    style: TextStyle(fontSize: 11, color: c.textTertiary),
                  ),
                ],
              ),
            ],
          ),
        ),
        if (pinnedTargetTitle != null)
          InkWell(
            borderRadius: BorderRadius.circular(QingyaRadius.pill),
            onTap: onClearPin,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
              decoration: BoxDecoration(
                color: liveColor.withValues(alpha: c.isDark ? 0.16 : 0.11),
                borderRadius: BorderRadius.circular(QingyaRadius.pill),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '已锁定：$pinnedTargetTitle',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: liveColor,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(Icons.close_rounded, size: 12, color: liveColor),
                ],
              ),
            ),
          )
        else
          Text(
            '悬停节点高亮对应链路 · 点击会话看详情',
            style: TextStyle(fontSize: 11, color: c.textTertiary),
          ),
      ],
    );
  }
}

class _MiniDashLegendPainter extends CustomPainter {
  const _MiniDashLegendPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()
      ..color = color
      ..strokeWidth = 1.8
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(Offset(0, size.height / 2), Offset(4.5, size.height / 2), p);
    canvas.drawLine(
      Offset(8.5, size.height / 2),
      Offset(13.5, size.height / 2),
      p,
    );
  }

  @override
  bool shouldRepaint(covariant _MiniDashLegendPainter oldDelegate) =>
      oldDelegate.color != color;
}

class _SpotlightState {
  const _SpotlightState({
    required this.focusLeft,
    required this.focusRight,
    this.calloutText,
    this.calloutColor,
  });

  final Set<String> focusLeft;
  final Set<String> focusRight;
  final String? calloutText;
  final Color? calloutColor;

  bool get hasSpotlight => focusLeft.isNotEmpty || focusRight.isNotEmpty;
}

class _FlowGeometry {
  const _FlowGeometry({
    required this.hubRect,
    required this.leftPorts,
    required this.rightPorts,
    this.leftViewportRect,
    this.rightViewportRect,
    this.leftScrollOffset = 0.0,
    this.rightScrollOffset = 0.0,
  });

  const _FlowGeometry.empty()
      : hubRect = null,
        leftPorts = const {},
        rightPorts = const {},
        leftViewportRect = null,
        rightViewportRect = null,
        leftScrollOffset = 0.0,
        rightScrollOffset = 0.0;

  final Rect? hubRect;
  final Map<String, Offset> leftPorts;
  final Map<String, Offset> rightPorts;
  final Rect? leftViewportRect;
  final Rect? rightViewportRect;
  final double leftScrollOffset;
  final double rightScrollOffset;

  static bool _rectClose(Rect? a, Rect? b) {
    if ((a == null) != (b == null)) return false;
    if (a == null || b == null) return true;
    return (a.left - b.left).abs() <= 0.6 &&
        (a.top - b.top).abs() <= 0.6 &&
        (a.width - b.width).abs() <= 0.6 &&
        (a.height - b.height).abs() <= 0.6;
  }

  bool closeTo(_FlowGeometry other) {
    if (!_rectClose(hubRect, other.hubRect)) return false;
    if (!_rectClose(leftViewportRect, other.leftViewportRect)) return false;
    if (!_rectClose(rightViewportRect, other.rightViewportRect)) return false;
    if ((leftScrollOffset - other.leftScrollOffset).abs() > 0.6 ||
        (rightScrollOffset - other.rightScrollOffset).abs() > 0.6) {
      return false;
    }
    if (leftPorts.length != other.leftPorts.length ||
        rightPorts.length != other.rightPorts.length) {
      return false;
    }
    for (final e in leftPorts.entries) {
      final o = other.leftPorts[e.key];
      if (o == null || (e.value - o).distanceSquared > 0.5) return false;
    }
    for (final e in rightPorts.entries) {
      final o = other.rightPorts[e.key];
      if (o == null || (e.value - o).distanceSquared > 0.5) return false;
    }
    return true;
  }
}

/// 静态背景层：边缘自然消隐的精密微点阵 + 十字刻度 + 纵横光学基准轴（离屏缓存，动画帧零重绘）。
class _SessionFlowBackdropPainter extends CustomPainter {
  const _SessionFlowBackdropPainter({
    required this.palette,
    required this.geometry,
    required this.spacious,
    required this.ultraSpacious,
  });

  final QingyaPalette palette;
  final _FlowGeometry geometry;
  final bool spacious;
  final bool ultraSpacious;

  @override
  void paint(Canvas canvas, Size size) {
    final hubRect = geometry.hubRect;
    final center = hubRect?.center ?? Offset(size.width / 2, size.height / 2);

    // 1. 径向渐隐微点阵与每隔 4 格的精密十字刻度（铺满可视宽高并向四边自然淡出）
    final step = ultraSpacious ? 26.0 : (spacious ? 24.0 : 22.0);
    final rx = math.max(240.0, size.width * 0.49);
    final ry = math.max(180.0, size.height * 0.50);
    final dotBase = palette.textTertiary;
    final maxAlpha = palette.isDark ? 0.22 : 0.19;

    final colStart = -((center.dx / step).floor());
    final colEnd = ((size.width - center.dx) / step).ceil();
    final rowStart = -((center.dy / step).floor());
    final rowEnd = ((size.height - center.dy) / step).ceil();

    final dotPaint = Paint();
    final crossPaint = Paint()
      ..strokeWidth = 0.75
      ..strokeCap = StrokeCap.round;

    final inflatedHub = hubRect?.inflate(8);

    for (var gx = colStart; gx <= colEnd; gx++) {
      final x = center.dx + gx * step;
      if (x < 4 || x > size.width - 4) continue;
      final nx = (x - center.dx) / rx;
      if (nx * nx >= 1.0) continue;
      for (var gy = rowStart; gy <= rowEnd; gy++) {
        final y = center.dy + gy * step;
        if (y < 4 || y > size.height - 4) continue;
        if (inflatedHub != null && inflatedHub.contains(Offset(x, y))) continue;
        final ny = (y - center.dy) / ry;
        final d2 = nx * nx + ny * ny;
        if (d2 >= 1.0) continue;
        final fade = (1.0 - d2) * (1.0 - d2);
        final alpha = maxAlpha * fade;
        if (alpha < 0.015) continue;

        if (spacious && gx % 4 == 0 && gy % 4 == 0 && alpha > 0.045) {
          crossPaint.color = dotBase.withValues(alpha: alpha * 1.12);
          const arm = 2.5;
          canvas.drawLine(Offset(x - arm, y), Offset(x + arm, y), crossPaint);
          canvas.drawLine(Offset(x, y - arm), Offset(x, y + arm), crossPaint);
        } else {
          dotPaint.color = dotBase.withValues(alpha: alpha);
          canvas.drawCircle(Offset(x, y), 1.0, dotPaint);
        }
      }
    }

    // 2. 贯穿中枢的极细水平 + 垂直光学基准轴
    final axisHalfH = math.min(size.width * 0.47, ultraSpacious ? 900.0 : 680.0);
    final axisHRect = Rect.fromLTRB(
      center.dx - axisHalfH,
      center.dy - 1,
      center.dx + axisHalfH,
      center.dy + 1,
    );
    canvas.drawLine(
      Offset(center.dx - axisHalfH, center.dy),
      Offset(center.dx + axisHalfH, center.dy),
      Paint()
        ..shader = LinearGradient(
          colors: [
            palette.border.withValues(alpha: 0.0),
            palette.border.withValues(alpha: palette.isDark ? 0.22 : 0.20),
            palette.border.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.5, 1.0],
        ).createShader(axisHRect)
        ..strokeWidth = 0.85,
    );
    if (spacious) {
      final axisHalfV = math.min(size.height * 0.45, ultraSpacious ? 460.0 : 320.0);
      final axisVRect = Rect.fromLTRB(
        center.dx - 1,
        center.dy - axisHalfV,
        center.dx + 1,
        center.dy + axisHalfV,
      );
      canvas.drawLine(
        Offset(center.dx, center.dy - axisHalfV),
        Offset(center.dx, center.dy + axisHalfV),
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              palette.border.withValues(alpha: 0.0),
              palette.border.withValues(alpha: palette.isDark ? 0.16 : 0.16),
              palette.border.withValues(alpha: 0.0),
            ],
            stops: const [0.0, 0.5, 1.0],
          ).createShader(axisVRect)
          ..strokeWidth = 0.8,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _SessionFlowBackdropPainter oldDelegate) {
    return oldDelegate.palette != palette ||
        !oldDelegate.geometry.closeTo(geometry) ||
        oldDelegate.spacious != spacious ||
        oldDelegate.ultraSpacious != ultraSpacious;
  }
}

/// 动态光学光纤与中枢呼吸光环层：
/// - 中枢背后克制的中性冰青呼吸柔光 + 舒缓扩散的外环呼吸涟漪（拒绝过绿光雾）
/// - 侧边分布式光学汇流排接入 + 滚动零延迟曲线跟随 + 边缘柔隐过渡
/// - 渐变光尾 + 三层高光先导光子 + 端口平滑渐入渐出包络 + 方向微标
class _SessionFlowCurvesPainter extends CustomPainter {
  const _SessionFlowCurvesPainter({
    required Listenable repaint,
    required this.clock,
    required this.palette,
    required this.geometry,
    required this.curveCache,
    required this.leftScrollCtrl,
    required this.rightScrollCtrl,
    required this.leftFadeNotifier,
    required this.rightFadeNotifier,
    required this.leftNodes,
    required this.hasFoldedCalmGroup,
    required this.completedGroupKey,
    required this.rightTargets,
    required this.focusLeftIds,
    required this.focusRightIds,
    required this.hasSpotlight,
    required this.isDormant,
    required this.hasWorking,
    required this.hasConfirm,
    required this.hasDone,
    required this.spacious,
    required this.ultraSpacious,
  }) : super(repaint: repaint);

  final SessionFlowAnimationClock clock;
  final QingyaPalette palette;
  final _FlowGeometry geometry;
  final _ScrollAwareFlowCache curveCache;
  final ScrollController leftScrollCtrl;
  final ScrollController rightScrollCtrl;
  final ValueNotifier<({bool top, bool bottom})> leftFadeNotifier;
  final ValueNotifier<({bool top, bool bottom})> rightFadeNotifier;
  final List<SessionFlowLeftNode> leftNodes;
  final bool hasFoldedCalmGroup;
  final String completedGroupKey;
  final List<SessionFlowTargetNode> rightTargets;
  final Set<String> focusLeftIds;
  final Set<String> focusRightIds;
  final bool hasSpotlight;
  final bool isDormant;
  final bool hasWorking;
  final bool hasConfirm;
  final bool hasDone;
  final bool spacious;
  final bool ultraSpacious;

  /// 绘制中枢背后的克制大气呼吸光与极细同心扩散呼吸环（低饱和、通透有生命感）。
  void _drawHubBreathingAura(Canvas canvas, Rect hubRect) {
    if (isDormant) return;
    final liveColor = _opticalLiveColor(palette);
    final auraColor = hasWorking
        ? Color.lerp(palette.primary, liveColor, 0.52)!
        : (hasConfirm
            ? palette.working
            : (hasDone ? liveColor : palette.border));
    final isLive = hasWorking || hasConfirm;
    final breath = isLive ? clock.breath : 0.25;
    final center = hubRect.center;

    // 1. 极克制呼吸柔光（透明度大幅收敛，彻底告别刺眼大绿光晕）
    final baseAlpha = isLive
        ? (palette.isDark
            ? (0.042 + 0.032 * breath)
            : (0.024 + 0.020 * breath))
        : (palette.isDark ? 0.032 : 0.018);
    final auraRadius = (ultraSpacious ? 310.0 : (spacious ? 245.0 : 185.0)) *
        (0.96 + 0.06 * breath);
    canvas.drawCircle(
      center,
      auraRadius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            auraColor.withValues(alpha: baseAlpha),
            auraColor.withValues(alpha: baseAlpha * 0.28),
            auraColor.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.45, 1.0],
        ).createShader(Rect.fromCircle(center: center, radius: auraRadius)),
    );

    // 2. 舒缓向外吐纳的精密圆角呼吸环（仅工作/待确认时呈现）
    if (isLive) {
      final w = clock.breathWave;
      final eased = Curves.easeOutCubic.transform(w);
      final expand = 5.0 + 22.0 * eased;
      final env = math.sin(w * math.pi);
      final ringAlpha =
          (palette.isDark ? 0.19 : 0.14) * env * env;
      if (ringAlpha > 0.005) {
        final corner = (ultraSpacious ? 20.0 : 18.0) + expand * 0.55;
        final ringRRect = RRect.fromRectAndRadius(
          hubRect.inflate(expand),
          Radius.circular(corner),
        );
        canvas.drawRRect(
          ringRRect,
          Paint()
            ..color = auraColor.withValues(alpha: ringAlpha)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.05 - 0.35 * eased,
        );
      }
    }
  }

  /// 在曲线中点绘制精致方向微标，静态与低动效下依然清晰指示数据流向。
  void _drawMidChevron(
    Canvas canvas,
    _SampledFlowCurve curve,
    Color color, {
    required double alpha,
    required bool highlighted,
  }) {
    if (curve.totalLength < 56 || alpha <= 0.02) return;
    final sample = curve.sampleAt(0.52);
    final pos = sample.pos;
    final angle = math.atan2(sample.tangent.dy, sample.tangent.dx);
    final wing = highlighted ? (spacious ? 4.8 : 4.2) : (spacious ? 4.1 : 3.6);
    const spread = 0.58;
    final backLeft = Offset(
      pos.dx - math.cos(angle - spread) * wing,
      pos.dy - math.sin(angle - spread) * wing,
    );
    final backRight = Offset(
      pos.dx - math.cos(angle + spread) * wing,
      pos.dy - math.sin(angle + spread) * wing,
    );
    final chevron = Path()
      ..moveTo(backLeft.dx, backLeft.dy)
      ..lineTo(pos.dx, pos.dy)
      ..lineTo(backRight.dx, backRight.dy);
    canvas.drawPath(
      chevron,
      Paint()
        ..color = color.withValues(alpha: alpha)
        ..style = PaintingStyle.stroke
        ..strokeWidth = highlighted ? 1.45 : 1.15
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );
  }

  /// 沿预采样曲线绘制呼吸式暖琥珀虚线（零 `computeMetrics()` 开销，端点平滑消隐）。
  void _drawConfirmDashedCurve(
    Canvas canvas,
    _SampledFlowCurve curve,
    Color color, {
    required double strokeWidth,
    required double alpha,
    required double edgeAlpha,
    required bool highlighted,
    required bool dimmed,
  }) {
    final total = curve.totalLength;
    if (total <= 8) return;

    // 极细琥珀底丝，保持拓扑连接完整不断裂
    canvas.drawPath(
      curve.fullPath,
      Paint()
        ..color = color.withValues(
          alpha: (dimmed ? 0.05 : (highlighted ? 0.24 : 0.13)) * edgeAlpha,
        )
        ..style = PaintingStyle.stroke
        ..strokeWidth = highlighted ? 1.35 : 1.0
        ..strokeCap = StrokeCap.round,
    );

    if (dimmed) return;

    const dashLen = 6.5;
    const gapLen = 7.5;
    const step = dashLen + gapLen;
    final shift = clock.dashOffset % step;
    final breathMod = 0.78 + 0.22 * clock.breath;

    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;

    var dist = -step + shift;
    while (dist < total) {
      final start = dist.clamp(0.0, total);
      final end = (dist + dashLen).clamp(0.0, total);
      if (end > start + 1.0) {
        final s0 = start / total;
        final s1 = end / total;
        final mid = (s0 + s1) * 0.5;
        final edgeFade =
            _smoothStep(0.0, 0.09, mid) * (1.0 - _smoothStep(0.91, 1.0, mid));
        final segAlpha = (alpha * breathMod * edgeFade * edgeAlpha).clamp(0.0, 1.0);
        if (segAlpha > 0.02) {
          paint.color = color.withValues(alpha: segAlpha);
          canvas.drawPath(curve.extractSubPath(s0, s1), paint);
        }
      }
      dist += step;
    }

    _drawMidChevron(
      canvas,
      curve,
      color,
      alpha: (highlighted ? 0.85 : 0.45) * edgeAlpha,
      highlighted: highlighted,
    );
  }

  /// 绘制单枚渐变光子彗星（真正沿弦向渐变淡出光尾 + 三层高光先导粒子 + 端口柔化包络）。
  void _drawPhotonComet(
    Canvas canvas,
    _SampledFlowCurve curve,
    Color trailColor,
    Color brightColor, {
    required double phase,
    required double tailFraction,
    required double intensity,
    required bool highlighted,
  }) {
    final total = curve.totalLength;
    if (total < 18) return;

    final sHeadRaw = phase * (1.0 + tailFraction * 0.88);
    final sHead = sHeadRaw.clamp(0.0, 1.0);
    final sTail = (sHeadRaw - tailFraction).clamp(0.0, 1.0);
    if (sHead <= sTail + 0.008) return;

    final enterEnv = _smoothStep(0.0, 0.08, sHeadRaw);
    final exitEnv = 1.0 - _smoothStep(0.96, 1.0 + tailFraction * 0.88, sHeadRaw);
    final trailAlpha = (enterEnv * exitEnv * intensity).clamp(0.0, 1.0);
    if (trailAlpha <= 0.01) return;

    final segPath = curve.extractSubPath(sTail, sHead);
    final tailPos = curve.sampleAt(sTail).pos;
    final headPos = curve.sampleAt(sHead).pos;
    final hasGradientSpan = (headPos - tailPos).distance > 2.5;

    // 1. 柔光外鞘尾迹（沿实际切线弦向渐变淡出，贴合任意斜率贝塞尔曲线）
    final bloomPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = highlighted ? 5.8 : 4.4
      ..strokeCap = StrokeCap.round;
    if (hasGradientSpan) {
      bloomPaint.shader = ui.Gradient.linear(
        tailPos,
        headPos,
        [
          trailColor.withValues(alpha: 0.0),
          trailColor.withValues(
            alpha: (palette.isDark ? 0.14 : 0.10) * trailAlpha,
          ),
          brightColor.withValues(
            alpha: (palette.isDark ? 0.24 : 0.17) * trailAlpha,
          ),
        ],
        const [0.0, 0.58, 1.0],
      );
    } else {
      bloomPaint.color = trailColor.withValues(alpha: 0.14 * trailAlpha);
    }
    canvas.drawPath(segPath, bloomPaint);

    // 2. 清晰渐亮主光芯（0% -> 62% -> 100% 丝绸光尾）
    final corePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = highlighted ? 2.25 : 1.75
      ..strokeCap = StrokeCap.round;
    if (hasGradientSpan) {
      corePaint.shader = ui.Gradient.linear(
        tailPos,
        headPos,
        [
          trailColor.withValues(alpha: 0.0),
          trailColor.withValues(alpha: 0.58 * trailAlpha),
          brightColor.withValues(
            alpha: (highlighted ? 0.98 : 0.90) * trailAlpha,
          ),
        ],
        const [0.0, 0.55, 1.0],
      );
    } else {
      corePaint.color = brightColor.withValues(alpha: 0.85 * trailAlpha);
    }
    canvas.drawPath(segPath, corePaint);

    // 3. 三层高光先导光子（入站/出站端点柔和显现与吸收）
    final headEnv =
        _smoothStep(0.0, 0.07, sHeadRaw) * (1.0 - _smoothStep(0.95, 1.05, sHeadRaw));
    final sparkAlpha = (headEnv * intensity).clamp(0.0, 1.0);
    if (sparkAlpha > 0.03) {
      final haloR = highlighted ? 6.2 : 5.0;
      final midR = highlighted ? 2.6 : 2.15;
      final coreR = highlighted ? 1.25 : 1.05;
      canvas.drawCircle(
        headPos,
        haloR,
        Paint()
          ..color = brightColor.withValues(
            alpha: (palette.isDark ? 0.24 : 0.18) * sparkAlpha,
          ),
      );
      canvas.drawCircle(
        headPos,
        midR,
        Paint()..color = brightColor.withValues(alpha: 0.88 * sparkAlpha),
      );
      canvas.drawCircle(
        headPos,
        coreR,
        Paint()
          ..color = (palette.isDark ? Colors.white : const Color(0xFFF6FFFD))
              .withValues(alpha: 0.96 * sparkAlpha),
      );
    }
  }

  /// 绘制工作中光学光纤通道：中性冷银微染光纤底轨 + 柔和外鞘 + 双包错峰渐变光子流。
  void _drawOpticalWorkingStream(
    Canvas canvas,
    _SampledFlowCurve curve, {
    required double phase,
    required bool towardsHub,
    required double weightBoost,
    required bool denseCadence,
    required double edgeAlpha,
    required bool highlighted,
    required bool dimmed,
  }) {
    final liveColor = _opticalLiveColor(palette);
    final brightColor = _opticalLiveBright(palette);
    final neutralRail = _opticalNeutralRail(palette);

    final railOuter = Color.lerp(neutralRail, liveColor, 0.28)!;
    final railHub = Color.lerp(neutralRail, liveColor, highlighted ? 0.78 : 0.52)!;
    final railWidth = (highlighted ? 1.85 : 1.25) + weightBoost;

    // 1. 极柔外鞘（聚焦或活跃态增添玻璃光纤层次）
    if (!dimmed) {
      canvas.drawPath(
        curve.fullPath,
        Paint()
          ..color = liveColor.withValues(
            alpha: (highlighted
                    ? (palette.isDark ? 0.13 : 0.09)
                    : (palette.isDark ? 0.055 : 0.042)) *
                edgeAlpha,
          )
          ..style = PaintingStyle.stroke
          ..strokeWidth = highlighted ? 5.6 : 4.2
          ..strokeCap = StrokeCap.round,
      );
    }

    // 2. 方向微渐变中性光学底轨（近中枢端略微提亮，保持克制通透）
    final outerAlpha = (dimmed
            ? 0.08
            : (highlighted
                ? (palette.isDark ? 0.44 : 0.40)
                : (palette.isDark ? 0.22 : 0.24))) *
        edgeAlpha;
    final hubAlpha = (dimmed
            ? 0.10
            : (highlighted
                ? (palette.isDark ? 0.78 : 0.70)
                : (palette.isDark ? 0.38 : 0.38))) *
        edgeAlpha;
    canvas.drawPath(
      curve.fullPath,
      Paint()
        ..shader = ui.Gradient.linear(
          curve.from,
          curve.to,
          towardsHub
              ? [
                  railOuter.withValues(alpha: outerAlpha),
                  railHub.withValues(alpha: hubAlpha),
                ]
              : [
                  railHub.withValues(alpha: hubAlpha),
                  railOuter.withValues(alpha: outerAlpha),
                ],
        )
        ..style = PaintingStyle.stroke
        ..strokeWidth = railWidth
        ..strokeCap = StrokeCap.round,
    );

    if (dimmed) return;

    // 3. 中点极精致方向微标
    _drawMidChevron(
      canvas,
      curve,
      highlighted ? brightColor : liveColor,
      alpha: (highlighted ? 0.82 : (palette.isDark ? 0.36 : 0.34)) * edgeAlpha,
      highlighted: highlighted,
    );

    // 4. 主光子彗星 + 错峰柔和副微光脉冲
    final total = curve.totalLength;
    if (total < 18) return;
    final primaryTail = ((total * 0.28).clamp(36.0, 96.0) / total).clamp(0.18, 0.38);
    _drawPhotonComet(
      canvas,
      curve,
      liveColor,
      brightColor,
      phase: phase,
      tailFraction: primaryTail,
      intensity: (highlighted ? 1.0 : 0.90) * edgeAlpha,
      highlighted: highlighted,
    );

    // 错峰 0.5 周期的轻盈次级微脉冲，让高速通道呈现连续有韵律的光学信息流
    final secondaryIntensity = (denseCadence
            ? (highlighted ? 0.68 : 0.56)
            : (highlighted ? 0.52 : 0.40)) *
        edgeAlpha;
    _drawPhotonComet(
      canvas,
      curve,
      liveColor,
      brightColor,
      phase: (phase + 0.5) % 1.0,
      tailFraction: primaryTail * 0.62,
      intensity: secondaryIntensity,
      highlighted: false,
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    final hubRect = geometry.hubRect;
    if (hubRect == null) return;

    // 0. 中枢背后克制呼吸光晕与舒缓扩散环
    _drawHubBreathingAura(canvas, hubRect);

    final leftPos = leftScrollCtrl.positions.length == 1
        ? leftScrollCtrl.positions.first
        : null;
    final rightPos = rightScrollCtrl.positions.length == 1
        ? rightScrollCtrl.positions.first
        : null;
    final leftScrollable = leftPos != null && leftPos.maxScrollExtent > 1.0;
    final rightScrollable = rightPos != null && rightPos.maxScrollExtent > 1.0;
    final leftFade = leftFadeNotifier.value;
    final rightFade = rightFadeNotifier.value;

    final resolved = curveCache.resolve(
      geometry: geometry,
      leftScrollOffset: leftPos?.pixels ?? 0.0,
      rightScrollOffset: rightPos?.pixels ?? 0.0,
      leftScrollable: leftScrollable,
      rightScrollable: rightScrollable,
      leftFadeTop: leftFade.top,
      leftFadeBottom: leftFade.bottom,
      rightFadeTop: rightFade.top,
      rightFadeBottom: rightFade.bottom,
    );

    final mutedTrack = _opticalNeutralRail(palette);

    // 1. 左栏会话 → 中枢左侧分布式汇流接入点
    for (var i = 0; i < leftNodes.length; i++) {
      final node = leftNodes[i];
      final link = resolved.left[node.id];
      if (link == null) continue;
      final hi = focusLeftIds.contains(node.id);
      final dim = hasSpotlight && !hi;

      if (node.isConfirm) {
        _drawConfirmDashedCurve(
          canvas,
          link.curve,
          palette.working,
          strokeWidth: hi ? 1.95 : 1.45,
          alpha: hi ? 0.94 : 0.72,
          edgeAlpha: link.edgeAlpha,
          highlighted: hi,
          dimmed: dim,
        );
      } else if (node.isWorking) {
        final tps = node.tps ?? 0;
        final phase = clock.phaseFor('L:${node.id}', (0.14 + i * 0.29) % 1.0);
        _drawOpticalWorkingStream(
          canvas,
          link.curve,
          phase: phase,
          towardsHub: true,
          weightBoost: tps >= 60 ? 0.25 : 0.0,
          denseCadence: tps >= 40,
          edgeAlpha: link.edgeAlpha,
          highlighted: hi,
          dimmed: dim,
        );
      } else {
        canvas.drawPath(
          link.curve.fullPath,
          Paint()
            ..color = mutedTrack.withValues(
              alpha: (dim ? 0.07 : (hi ? 0.68 : (palette.isDark ? 0.17 : 0.38))) *
                  link.edgeAlpha,
            )
            ..style = PaintingStyle.stroke
            ..strokeWidth = hi ? 1.55 : 1.1
            ..strokeCap = StrokeCap.round,
        );
      }
    }

    // 1b. 已折叠的「已完成」分组汇入细丝
    if (hasFoldedCalmGroup) {
      final groupLink = resolved.left[completedGroupKey];
      if (groupLink != null) {
        final hi = focusLeftIds.contains(completedGroupKey);
        final dim = hasSpotlight && !hi;
        canvas.drawPath(
          groupLink.curve.fullPath,
          Paint()
            ..color = mutedTrack.withValues(
              alpha: (dim ? 0.06 : (hi ? 0.68 : (palette.isDark ? 0.22 : 0.42))) *
                  groupLink.edgeAlpha,
            )
            ..style = PaintingStyle.stroke
            ..strokeWidth = hi ? 1.6 : 1.2
            ..strokeCap = StrokeCap.round,
        );
      }
    }

    // 2. 中枢右侧分布式汇流接入点 → 右栏去向节点
    for (var i = 0; i < rightTargets.length; i++) {
      final target = rightTargets[i];
      final link = resolved.right[target.id];
      if (link == null) continue;
      final hi = focusRightIds.contains(target.id);
      final dim = hasSpotlight && !hi;

      if (target.hasWorking) {
        final phase = clock.phaseFor('R:${target.id}', (0.28 + i * 0.23) % 1.0);
        final shareBoost = (target.shareRatio * 0.55).clamp(0.0, 0.55);
        _drawOpticalWorkingStream(
          canvas,
          link.curve,
          phase: phase,
          towardsHub: false,
          weightBoost: shareBoost,
          denseCadence: target.avgTps >= 40 || target.workingCount > 1,
          edgeAlpha: link.edgeAlpha,
          highlighted: hi,
          dimmed: dim,
        );
      } else if (target.hasConfirmOnly) {
        _drawConfirmDashedCurve(
          canvas,
          link.curve,
          palette.working,
          strokeWidth: hi ? 1.9 : 1.4,
          alpha: hi ? 0.90 : 0.66,
          edgeAlpha: link.edgeAlpha,
          highlighted: hi,
          dimmed: dim,
        );
      } else {
        canvas.drawPath(
          link.curve.fullPath,
          Paint()
            ..color = mutedTrack.withValues(
              alpha: (dim ? 0.07 : (hi ? 0.65 : (palette.isDark ? 0.15 : 0.35))) *
                  link.edgeAlpha,
            )
            ..style = PaintingStyle.stroke
            ..strokeWidth = hi ? 1.5 : 1.1
            ..strokeCap = StrokeCap.round,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _SessionFlowCurvesPainter oldDelegate) {
    return oldDelegate.palette != palette ||
        !oldDelegate.geometry.closeTo(geometry) ||
        oldDelegate.hasFoldedCalmGroup != hasFoldedCalmGroup ||
        oldDelegate.hasSpotlight != hasSpotlight ||
        oldDelegate.isDormant != isDormant ||
        oldDelegate.hasWorking != hasWorking ||
        oldDelegate.hasConfirm != hasConfirm ||
        oldDelegate.hasDone != hasDone ||
        oldDelegate.spacious != spacious ||
        oldDelegate.ultraSpacious != ultraSpacious ||
        !setEquals(oldDelegate.focusLeftIds, focusLeftIds) ||
        !setEquals(oldDelegate.focusRightIds, focusRightIds) ||
        !identical(oldDelegate.leftNodes, leftNodes) ||
        !identical(oldDelegate.rightTargets, rightTargets);
  }
}

/// 前景端口层：在中枢左右边缘绘制精密光学汇流排与分布式微插座环，卡片边缘端口随滚动零延迟跟随。
class _SessionFlowPortsPainter extends CustomPainter {
  const _SessionFlowPortsPainter({
    required Listenable repaint,
    required this.clock,
    required this.palette,
    required this.geometry,
    required this.curveCache,
    required this.leftScrollCtrl,
    required this.rightScrollCtrl,
    required this.leftFadeNotifier,
    required this.rightFadeNotifier,
    required this.leftNodes,
    required this.hasFoldedCalmGroup,
    required this.completedGroupKey,
    required this.rightTargets,
    required this.focusLeftIds,
    required this.focusRightIds,
    required this.hasSpotlight,
    required this.isDormant,
  }) : super(repaint: repaint);

  final SessionFlowAnimationClock clock;
  final QingyaPalette palette;
  final _FlowGeometry geometry;
  final _ScrollAwareFlowCache curveCache;
  final ScrollController leftScrollCtrl;
  final ScrollController rightScrollCtrl;
  final ValueNotifier<({bool top, bool bottom})> leftFadeNotifier;
  final ValueNotifier<({bool top, bool bottom})> rightFadeNotifier;
  final List<SessionFlowLeftNode> leftNodes;
  final bool hasFoldedCalmGroup;
  final String completedGroupKey;
  final List<SessionFlowTargetNode> rightTargets;
  final Set<String> focusLeftIds;
  final Set<String> focusRightIds;
  final bool hasSpotlight;
  final bool isDormant;

  void _drawPortRing(
    Canvas canvas,
    Offset center,
    Color ringColor, {
    required double radius,
    required double strokeWidth,
    bool glowing = false,
    double pulseIntensity = 0.0,
    double alpha = 1.0,
    bool showInnerCore = false,
  }) {
    if (alpha <= 0.015) return;
    if (glowing || pulseIntensity > 0.05) {
      final glowAlpha =
          ((palette.isDark ? 0.16 : 0.12) + 0.22 * pulseIntensity) * alpha;
      canvas.drawCircle(
        center,
        radius + 2.6 + 2.2 * pulseIntensity,
        Paint()..color = ringColor.withValues(alpha: glowAlpha.clamp(0.0, 0.5)),
      );
    }
    canvas.drawCircle(
      center,
      radius,
      Paint()..color = palette.scaffold.withValues(alpha: alpha),
    );
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..color = ringColor.withValues(alpha: alpha)
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth,
    );
    if (showInnerCore) {
      canvas.drawCircle(
        center,
        (radius * 0.36).clamp(1.1, 1.9),
        Paint()
          ..color = ringColor.withValues(
            alpha: (0.65 + 0.35 * pulseIntensity) * alpha,
          ),
      );
    }
  }

  /// 在中枢单侧绘制极细竖向光学汇流排轨道，将多个分布接入微端口收拢为一个精密模块。
  void _drawBusbarRail(
    Canvas canvas,
    double x,
    List<double> dockYs,
    Color accent,
  ) {
    if (dockYs.length < 2) return;
    var minY = dockYs.first;
    var maxY = dockYs.first;
    for (final y in dockYs) {
      if (y < minY) minY = y;
      if (y > maxY) maxY = y;
    }
    if (maxY - minY < 4) return;
    final p0 = Offset(x, minY - 4.0);
    final p1 = Offset(x, maxY + 4.0);
    canvas.drawLine(
      p0,
      p1,
      Paint()
        ..strokeWidth = 1.8
        ..strokeCap = StrokeCap.round
        ..shader = ui.Gradient.linear(
          p0,
          p1,
          [
            palette.hairline.withValues(alpha: 0.25),
            Color.lerp(palette.hairline, accent, 0.35)!
                .withValues(alpha: palette.isDark ? 0.65 : 0.55),
            palette.hairline.withValues(alpha: 0.25),
          ],
          const [0.0, 0.5, 1.0],
        ),
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    final hubRect = geometry.hubRect;
    if (hubRect == null) return;

    final liveColor = _opticalLiveColor(palette);
    final hasAnyWorking = leftNodes.any((n) => n.isWorking);
    final hasAnyConfirm = leftNodes.any((n) => n.isConfirm);
    final isLive = !isDormant && (hasAnyWorking || hasAnyConfirm);
    final breath = isLive ? clock.breath : 0.0;

    final leftPos = leftScrollCtrl.positions.length == 1
        ? leftScrollCtrl.positions.first
        : null;
    final rightPos = rightScrollCtrl.positions.length == 1
        ? rightScrollCtrl.positions.first
        : null;
    final leftScrollable = leftPos != null && leftPos.maxScrollExtent > 1.0;
    final rightScrollable = rightPos != null && rightPos.maxScrollExtent > 1.0;
    final leftFade = leftFadeNotifier.value;
    final rightFade = rightFadeNotifier.value;

    final resolved = curveCache.resolve(
      geometry: geometry,
      leftScrollOffset: leftPos?.pixels ?? 0.0,
      rightScrollOffset: rightPos?.pixels ?? 0.0,
      leftScrollable: leftScrollable,
      rightScrollable: rightScrollable,
      leftFadeTop: leftFade.top,
      leftFadeBottom: leftFade.bottom,
      rightFadeTop: rightFade.top,
      rightFadeBottom: rightFade.bottom,
    );

    final hubSocketColor = isDormant
        ? palette.textTertiary
        : (hasAnyWorking
            ? liveColor
            : (hasAnyConfirm ? palette.working : palette.border));

    // 1. 中枢左侧分布式汇流排与微插座环（无链接或静息时绘制居中主插座）
    final leftResolvedCount = resolved.left.length;
    if (isDormant || leftResolvedCount == 0) {
      _drawPortRing(
        canvas,
        Offset(hubRect.left, hubRect.center.dy),
        hubSocketColor,
        radius: 4.8,
        strokeWidth: 1.6,
      );
    } else {
      final dockYs = [for (final l in resolved.left.values) l.hubDock.dy];
      _drawBusbarRail(canvas, hubRect.left, dockYs, hubSocketColor);
      final pinR = leftResolvedCount == 1
          ? 4.6
          : (leftResolvedCount >= 5 ? 3.0 : 3.5);
      final pinStroke = leftResolvedCount == 1 ? 1.6 : 1.35;

      for (final node in leftNodes) {
        final link = resolved.left[node.id];
        if (link == null) continue;
        final hi = focusLeftIds.contains(node.id);
        final dim = hasSpotlight && !hi;
        final col = node.isConfirm
            ? palette.working
            : (node.isWorking ? liveColor : palette.border);
        final arrival =
            node.isWorking ? clock.leftSocketPulseFor('L:${node.id}') : 0.0;
        final pulse = !dim && node.isLive
            ? (breath * 0.30 + arrival * 0.78).clamp(0.0, 1.0)
            : 0.0;
        _drawPortRing(
          canvas,
          link.hubDock,
          col,
          radius: hi ? pinR + 0.5 : pinR,
          strokeWidth: pinStroke,
          glowing: !dim && (node.isLive || hi),
          pulseIntensity: pulse,
          alpha: (dim ? 0.25 : 1.0) * link.edgeAlpha,
          showInnerCore: !dim && (node.isLive || hi),
        );
      }

      if (hasFoldedCalmGroup) {
        final gLink = resolved.left[completedGroupKey];
        if (gLink != null) {
          final hi = focusLeftIds.contains(completedGroupKey);
          final dim = hasSpotlight && !hi;
          _drawPortRing(
            canvas,
            gLink.hubDock,
            palette.border,
            radius: hi ? pinR + 0.4 : pinR,
            strokeWidth: pinStroke,
            alpha: (dim ? 0.22 : 0.9) * gLink.edgeAlpha,
          );
        }
      }
    }

    // 2. 中枢右侧分布式汇流排与微插座环
    final rightResolvedCount = resolved.right.length;
    if (isDormant || rightResolvedCount == 0) {
      _drawPortRing(
        canvas,
        Offset(hubRect.right, hubRect.center.dy),
        hubSocketColor,
        radius: 4.8,
        strokeWidth: 1.6,
      );
    } else {
      final dockYs = [for (final l in resolved.right.values) l.hubDock.dy];
      _drawBusbarRail(canvas, hubRect.right, dockYs, hubSocketColor);
      final pinR = rightResolvedCount == 1
          ? 4.6
          : (rightResolvedCount >= 5 ? 3.0 : 3.5);
      final pinStroke = rightResolvedCount == 1 ? 1.6 : 1.35;

      for (final target in rightTargets) {
        final link = resolved.right[target.id];
        if (link == null) continue;
        final hi = focusRightIds.contains(target.id);
        final dim = hasSpotlight && !hi;
        final col = target.hasWorking
            ? liveColor
            : (target.hasConfirmOnly ? palette.working : palette.border);
        final depart = target.hasWorking
            ? clock.rightSocketPulseFor('R:${target.id}')
            : 0.0;
        final active = target.hasWorking || target.hasConfirmOnly;
        final pulse = !dim && active
            ? (breath * 0.30 + depart * 0.78).clamp(0.0, 1.0)
            : 0.0;
        _drawPortRing(
          canvas,
          link.hubDock,
          col,
          radius: hi ? pinR + 0.5 : pinR,
          strokeWidth: pinStroke,
          glowing: !dim && (active || hi),
          pulseIntensity: pulse,
          alpha: (dim ? 0.25 : 1.0) * link.edgeAlpha,
          showInnerCore: !dim && (active || hi),
        );
      }
    }

    // 3. 左栏会话卡片右边缘端口环（随滚动同步并按边缘遮罩淡出）
    for (final node in leftNodes) {
      final link = resolved.left[node.id];
      if (link == null) continue;
      final hi = focusLeftIds.contains(node.id);
      final dim = hasSpotlight && !hi;
      final col = node.isConfirm
          ? palette.working
          : (node.isWorking ? liveColor : palette.border);
      _drawPortRing(
        canvas,
        link.cardPort,
        col,
        radius: hi ? 3.8 : 3.2,
        strokeWidth: 1.35,
        glowing: !dim && (node.isLive || hi),
        pulseIntensity: !dim && node.isLive ? breath * 0.42 : 0.0,
        alpha: (dim ? 0.25 : 1.0) * link.edgeAlpha,
        showInnerCore: !dim && (node.isLive || hi),
      );
    }
    if (hasFoldedCalmGroup) {
      final gLink = resolved.left[completedGroupKey];
      if (gLink != null) {
        final hi = focusLeftIds.contains(completedGroupKey);
        final dim = hasSpotlight && !hi;
        _drawPortRing(
          canvas,
          gLink.cardPort,
          palette.border,
          radius: hi ? 3.6 : 3.0,
          strokeWidth: 1.3,
          alpha: (dim ? 0.22 : 0.9) * gLink.edgeAlpha,
        );
      }
    }

    // 4. 右栏去向卡片左边缘端口环
    for (final target in rightTargets) {
      final link = resolved.right[target.id];
      if (link == null) continue;
      final hi = focusRightIds.contains(target.id);
      final dim = hasSpotlight && !hi;
      final col = target.hasWorking
          ? liveColor
          : (target.hasConfirmOnly ? palette.working : palette.border);
      final active = target.hasWorking || target.hasConfirmOnly;
      _drawPortRing(
        canvas,
        link.cardPort,
        col,
        radius: hi ? 3.8 : 3.2,
        strokeWidth: 1.35,
        glowing: !dim && (active || hi),
        pulseIntensity: !dim && active ? breath * 0.42 : 0.0,
        alpha: (dim ? 0.25 : 1.0) * link.edgeAlpha,
        showInnerCore: !dim && (active || hi),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _SessionFlowPortsPainter oldDelegate) {
    return oldDelegate.palette != palette ||
        !oldDelegate.geometry.closeTo(geometry) ||
        oldDelegate.hasFoldedCalmGroup != hasFoldedCalmGroup ||
        oldDelegate.hasSpotlight != hasSpotlight ||
        !setEquals(oldDelegate.focusLeftIds, focusLeftIds) ||
        !setEquals(oldDelegate.focusRightIds, focusRightIds) ||
        oldDelegate.isDormant != isDormant ||
        !identical(oldDelegate.leftNodes, leftNodes) ||
        !identical(oldDelegate.rightTargets, rightTargets);
  }
}
