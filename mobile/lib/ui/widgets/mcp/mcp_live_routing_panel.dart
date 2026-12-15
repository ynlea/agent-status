import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/api/mcp_live_ws_client.dart';
import '../../../data/desktop/desktop_platform.dart';
import '../../../data/desktop/window_controller.dart';
import '../../../data/prefs/active_connection.dart';
import '../../../data/repo/mcp_repository.dart';
import '../../../data/repo/status_repository.dart';
import '../../../domain/formatters.dart';
import '../../../domain/mcp_models.dart';
import '../../../domain/mcp_service_catalog.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import '../common/agent_icon.dart';
import '../common/brand_mark.dart';
import '../common/dashboard_card.dart';
import '../common/glass_surface.dart';
import '../common/smooth_scroll.dart';
import 'mcp_call_detail_sheet.dart';
import 'mcp_common_widgets.dart';
import 'mcp_service_detail_sheet.dart';
import 'mcp_session_detail_sheet.dart';

/// 实时路由舞台的克制光学主色调（与会话流向舞台同源，以通透冰青玉色取代刺眼亮绿）。
Color _routingOpticalTeal(QingyaPalette c) =>
    Color.lerp(c.done, c.primary, c.isDark ? 0.38 : 0.34)!;

/// 光子彗头高亮核心色（带微珍珠白提亮，深浅双主题通透清晰）。
Color _routingOpticalBright(QingyaPalette c, Color base) => c.isDark
    ? Color.lerp(base, const Color(0xFFEAFEFF), 0.44)!
    : Color.lerp(base, const Color(0xFF32C9BA), 0.22)!;

/// 中性冷银光纤底轨色。
Color _routingNeutralRail(QingyaPalette c) => c.isDark
    ? Color.lerp(c.border, Colors.white, 0.14)!
    : Color.lerp(c.border, c.textSecondary, 0.10)!;

/// 平滑过渡步进函数，用于滚动边缘淡入淡出与光子起落包络。
double _routingSmoothStep(double edge0, double edge1, double x) {
  if (edge0 == edge1) return x < edge0 ? 0.0 : 1.0;
  final t = ((x - edge0) / (edge1 - edge0)).clamp(0.0, 1.0);
  return t * t * (3.0 - 2.0 * t);
}

/// 实时路由连续单调动画时钟：
/// - 在途调用时按链路独立积分连续相位，驱动双包光学流光与枢纽柔和呼吸，杜绝周期回绕跳变
/// - 单次完成或手动回放脉冲时推进有限周期并在结束时自动收敛停帧，静息态零 GPU 开销
class McpRoutingAnimationClock extends ChangeNotifier {
  McpRoutingAnimationClock({
    double initialBreathPhase = 0.28,
  }) : _breathPhase = initialBreathPhase;

  static const double _breathPeriodSec = 4.2;
  static const double _pulseDurationSec = 1.22;

  double _breathPhase;
  double _pulseProgress = 0.0;
  bool _pulseActive = false;
  final Map<String, double> _phases = {};
  final Map<String, double> _rates = {};

  /// 平滑呼吸曲线（0..1，余弦缓动，无折点）。
  double get breath => 0.5 - 0.5 * math.cos(_breathPhase * math.pi * 2);

  /// 呼吸扩散波纹线性相位（0..1）。
  double get breathWave => _breathPhase;

  /// 单次调用回放/完成脉冲进度（0..1）。
  double get pulseProgress => _pulseProgress;

  bool get isPulseActive => _pulseActive;

  double phaseFor(String key, [double fallback = 0.24]) =>
      _phases[key] ?? fallback;

  /// 同步当前在途链路速率，绝不重置已运行链路相位。
  void syncInFlightRoutes(Set<String> leftIds, Set<String> rightIds) {
    final nextRates = <String, double>{};
    final seeds = <String, double>{};
    var i = 0;
    for (final id in leftIds) {
      final key = 'L:$id';
      nextRates[key] = 0.54;
      seeds[key] = (0.12 + i * 0.29) % 1.0;
      i++;
    }
    var j = 0;
    for (final id in rightIds) {
      final key = 'R:$id';
      nextRates[key] = 0.54;
      seeds[key] = (0.34 + j * 0.23) % 1.0;
      j++;
    }
    _rates
      ..clear()
      ..addAll(nextRates);
    _phases.removeWhere((k, _) => !nextRates.containsKey(k));
    for (final entry in nextRates.entries) {
      _phases.putIfAbsent(entry.key, () => (seeds[entry.key] ?? 0.24) % 1.0);
    }
  }

  /// 触发一次有限时长的定向回放/完成光粒脉冲。
  void startPulse() {
    _pulseActive = true;
    _pulseProgress = 0.0;
    notifyListeners();
  }

  /// 清除当前脉冲状态。
  void clearPulse() {
    if (!_pulseActive && _pulseProgress == 0.0) return;
    _pulseActive = false;
    _pulseProgress = 0.0;
    notifyListeners();
  }

  /// 按帧推进连续相位与单次脉冲；返回本次是否刚刚完成单次脉冲。
  bool advance(Duration dt) {
    final sec = (dt.inMicroseconds / 1000000.0).clamp(0.0, 0.12);
    if (sec <= 0) return false;
    _breathPhase = (_breathPhase + sec / _breathPeriodSec) % 1.0;
    for (final entry in _rates.entries) {
      final cur = _phases[entry.key] ?? 0.0;
      _phases[entry.key] = (cur + sec * entry.value) % 1.0;
    }
    var pulseFinished = false;
    if (_pulseActive) {
      _pulseProgress += sec / _pulseDurationSec;
      if (_pulseProgress >= 1.0) {
        _pulseProgress = 1.0;
        _pulseActive = false;
        pulseFinished = true;
      }
    }
    notifyListeners();
    return pulseFinished;
  }

  double leftSocketPulseFor(String id) {
    final p = _phases['L:$id'];
    if (p == null) return 0.0;
    final d = _circularDist(p, 0.94);
    return math.exp(-(d * d) / (2 * 0.07 * 0.07));
  }

  double rightSocketPulseFor(String id) {
    final p = _phases['R:$id'];
    if (p == null) return 0.0;
    final d = _circularDist(p, 0.06);
    return math.exp(-(d * d) / (2 * 0.07 * 0.07));
  }

  double _circularDist(double a, double b) {
    final d = (a - b).abs();
    return d > 0.5 ? 1.0 - d : d;
  }
}

/// 预采样等弧长三次贝塞尔曲线缓存，消除每帧 `Path.computeMetrics()` 重算开销。
class _SampledRoutingCurve {
  const _SampledRoutingCurve({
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

  factory _SampledRoutingCurve.between(
    Offset a,
    Offset b, {
    required bool towardsHub,
    required double hubAngle,
    int samples = 64,
  }) {
    final dx = (b.dx - a.dx).abs();
    final tension = (dx * 0.46).clamp(28.0, 260.0);
    // 圆形中枢一侧沿外法线轻度偏置切向，使光纤如光学接口般柔和贴合圆弧且永不穿入圆心
    final radX = math.cos(hubAngle);
    final radY = math.sin(hubAngle) * 0.34;
    final radLen = math.sqrt(radX * radX + radY * radY);
    final outward = radLen > 1e-6
        ? Offset(radX / radLen, radY / radLen)
        : Offset(towardsHub ? -1.0 : 1.0, 0.0);
    final hubTension = tension * 0.92;

    final Offset c1;
    final Offset c2;
    if (towardsHub) {
      c1 = Offset(a.dx + tension, a.dy);
      c2 = Offset(b.dx + outward.dx * hubTension, b.dy + outward.dy * hubTension);
    } else {
      c1 = Offset(a.dx + outward.dx * hubTension, a.dy + outward.dy * hubTension);
      c2 = Offset(b.dx - tension, b.dy);
    }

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
      return _SampledRoutingCurve(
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
      final frac =
          segLen > 1e-6 ? ((target - segStart) / segLen).clamp(0.0, 1.0) : 0.0;
      pts[i] = Offset.lerp(rawPts[cursor], rawPts[cursor + 1], frac)!;
    }

    final tans = List<Offset>.filled(samples + 1, const Offset(1, 0));
    for (var i = 0; i <= samples; i++) {
      final prev = pts[math.max(0, i - 1)];
      final next = pts[math.min(samples, i + 1)];
      final diff = next - prev;
      final len = diff.distance;
      tans[i] =
          len > 1e-6 ? Offset(diff.dx / len, diff.dy / len) : const Offset(1, 0);
    }

    return _SampledRoutingCurve(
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

/// 计算圆形网关核心左右弧面上的分布式接入极角（弧度），保证自上而下严格保序、互不交叉。
/// - 左侧以 π（9 点钟）为中心展开：顶部节点偏向上左弧（π + θ），底部节点偏向下左弧（π - θ）
/// - 右侧以 0（3 点钟）为中心展开：顶部节点偏向上右弧（-θ），底部节点偏向下右弧（+θ）
@visibleForTesting
List<double> computeDistributedArcAngles({
  required List<double> portYs,
  required bool leftSide,
  Rect? laneViewport,
  bool isScrollable = false,
  double maxHalfAngle = 0.66, // ~38 deg
}) {
  final n = portYs.length;
  if (n == 0) return const [];
  final baseAngle = leftSide ? math.pi : 0.0;
  if (n == 1 && !isScrollable) return [baseAngle];

  if (isScrollable && laneViewport != null && laneViewport.height > 24) {
    final laneCenterY = laneViewport.center.dy;
    final laneHalfH = math.max(24.0, laneViewport.height * 0.5);
    return [
      for (final y in portYs)
        leftSide
            ? math.pi -
                ((y - laneCenterY) / laneHalfH).clamp(-1.0, 1.0) * maxHalfAngle
            : ((y - laneCenterY) / laneHalfH).clamp(-1.0, 1.0) * maxHalfAngle,
    ];
  }

  final indexed = [
    for (var i = 0; i < n; i++) (index: i, y: portYs[i]),
  ]..sort((a, b) => a.y.compareTo(b.y));

  final effectiveHalf =
      n <= 1 ? 0.0 : math.min(maxHalfAngle, (n - 1) * 0.145);
  final result = List<double>.filled(n, baseAngle);
  for (var rank = 0; rank < n; rank++) {
    final frac = n == 1 ? 0.5 : rank / (n - 1);
    final normalized = (frac - 0.5) * 2.0; // -1 (top) .. +1 (bottom)
    result[indexed[rank].index] =
        leftSide ? math.pi - normalized * effectiveHalf : normalized * effectiveHalf;
  }
  return result;
}

class _ResolvedRoutingLink {
  const _ResolvedRoutingLink({
    required this.id,
    required this.cardPort,
    required this.hubDock,
    required this.hubAngle,
    required this.edgeAlpha,
    required this.curve,
  });

  final String id;
  final Offset cardPort;
  final Offset hubDock;
  final double hubAngle;
  final double edgeAlpha;
  final _SampledRoutingCurve curve;
}

/// 滚动感知的弧面落点与等弧长曲线缓存：静止帧 100% 命中零重算，滚动帧零延迟贴合卡片边缘。
class _ScrollAwareRoutingCache {
  _MeasuredGeometry _cachedGeo = const _MeasuredGeometry.empty();
  Size _cachedSize = Size.zero;
  double _cachedLeftScroll = double.nan;
  double _cachedRightScroll = double.nan;
  bool _cachedLeftScrollable = false;
  bool _cachedRightScrollable = false;
  bool _cachedLeftFadeTop = false;
  bool _cachedLeftFadeBottom = false;
  bool _cachedRightFadeTop = false;
  bool _cachedRightFadeBottom = false;
  Map<String, _ResolvedRoutingLink> _leftLinks = const {};
  Map<String, _ResolvedRoutingLink> _rightLinks = const {};

  ({
    Map<String, _ResolvedRoutingLink> left,
    Map<String, _ResolvedRoutingLink> right,
  }) resolve({
    required Size size,
    required _MeasuredGeometry geometry,
    required List<String> leftIds,
    required List<String> rightIds,
    required double leftWidth,
    required double rightWidth,
    required double leftScrollOffset,
    required double rightScrollOffset,
    required bool leftScrollable,
    required bool rightScrollable,
    required bool leftFadeTop,
    required bool leftFadeBottom,
    required bool rightFadeTop,
    required bool rightFadeBottom,
  }) {
    final sameGeo = identical(_cachedGeo, geometry) && _cachedSize == size;
    final sameScroll =
        (_cachedLeftScroll - leftScrollOffset).abs() < 0.05 &&
            (_cachedRightScroll - rightScrollOffset).abs() < 0.05 &&
            _cachedLeftScrollable == leftScrollable &&
            _cachedRightScrollable == rightScrollable &&
            _cachedLeftFadeTop == leftFadeTop &&
            _cachedLeftFadeBottom == leftFadeBottom &&
            _cachedRightFadeTop == rightFadeTop &&
            _cachedRightFadeBottom == rightFadeBottom;
    if (sameGeo && sameScroll) {
      return (left: _leftLinks, right: _rightLinks);
    }

    _cachedGeo = geometry;
    _cachedSize = size;
    _cachedLeftScroll = leftScrollOffset;
    _cachedRightScroll = rightScrollOffset;
    _cachedLeftScrollable = leftScrollable;
    _cachedRightScrollable = rightScrollable;
    _cachedLeftFadeTop = leftFadeTop;
    _cachedLeftFadeBottom = leftFadeBottom;
    _cachedRightFadeTop = rightFadeTop;
    _cachedRightFadeBottom = rightFadeBottom;

    final hubCenter =
        geometry.hubCenter ?? Offset(size.width / 2, size.height / 2 - 12);
    final dockRadius = math.max(18.0, geometry.hubRadius - 0.5);

    final leftDelta = leftScrollOffset - geometry.leftScrollOffset;
    final rightDelta = rightScrollOffset - geometry.rightScrollOffset;

    _leftLinks = _buildSide(
      ids: leftIds,
      measuredPorts: geometry.leftPorts,
      fallbackX: 4.0 + leftWidth,
      size: size,
      scrollDelta: leftDelta,
      viewport: geometry.leftViewportRect,
      isScrollable: leftScrollable,
      fadeTop: leftFadeTop,
      fadeBottom: leftFadeBottom,
      hubCenter: hubCenter,
      dockRadius: dockRadius,
      leftSide: true,
    );
    _rightLinks = _buildSide(
      ids: rightIds,
      measuredPorts: geometry.rightPorts,
      fallbackX: size.width - 4.0 - rightWidth,
      size: size,
      scrollDelta: rightDelta,
      viewport: geometry.rightViewportRect,
      isScrollable: rightScrollable,
      fadeTop: rightFadeTop,
      fadeBottom: rightFadeBottom,
      hubCenter: hubCenter,
      dockRadius: dockRadius,
      leftSide: false,
    );
    return (left: _leftLinks, right: _rightLinks);
  }

  Map<String, _ResolvedRoutingLink> _buildSide({
    required List<String> ids,
    required Map<String, Offset> measuredPorts,
    required double fallbackX,
    required Size size,
    required double scrollDelta,
    required Rect? viewport,
    required bool isScrollable,
    required bool fadeTop,
    required bool fadeBottom,
    required Offset hubCenter,
    required double dockRadius,
    required bool leftSide,
  }) {
    if (ids.isEmpty) return const {};
    final activeEntries = <({String id, Offset port, double alpha})>[];
    for (var i = 0; i < ids.length; i++) {
      final id = ids[i];
      final measured = measuredPorts[id];
      final Offset livePort;
      if (measured != null) {
        livePort = Offset(measured.dx, measured.dy - scrollDelta);
      } else {
        final fallbackY = ids.length <= 1
            ? size.height / 2
            : 74.0 +
                math.max(48.0, size.height - 148.0) * (i / (ids.length - 1));
        livePort = Offset(fallbackX, fallbackY);
      }
      final alpha = _laneEdgeAlpha(
        livePort.dy,
        viewport: viewport,
        isScrollable: isScrollable,
        fadeTop: fadeTop,
        fadeBottom: fadeBottom,
      );
      if (alpha <= 0.015) continue;
      activeEntries.add((id: id, port: livePort, alpha: alpha));
    }
    if (activeEntries.isEmpty) return const {};

    final angles = computeDistributedArcAngles(
      portYs: [for (final a in activeEntries) a.port.dy],
      leftSide: leftSide,
      laneViewport: viewport,
      isScrollable: isScrollable,
    );

    final out = <String, _ResolvedRoutingLink>{};
    for (var i = 0; i < activeEntries.length; i++) {
      final item = activeEntries[i];
      final ang = angles[i];
      final dock = Offset(
        hubCenter.dx + math.cos(ang) * dockRadius,
        hubCenter.dy + math.sin(ang) * dockRadius,
      );
      final curve = leftSide
          ? _SampledRoutingCurve.between(
              item.port,
              dock,
              towardsHub: true,
              hubAngle: ang,
            )
          : _SampledRoutingCurve.between(
              dock,
              item.port,
              towardsHub: false,
              hubAngle: ang,
            );
      out[item.id] = _ResolvedRoutingLink(
        id: item.id,
        cardPort: item.port,
        hubDock: dock,
        hubAngle: ang,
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
        ? _routingSmoothStep(viewport.top - 4.0, viewport.top + 30.0, y)
        : (y >= viewport.top - 12.0 ? 1.0 : 0.0);
    final botA = fadeBottom
        ? (1.0 -
            _routingSmoothStep(viewport.bottom - 30.0, viewport.bottom + 4.0, y))
        : (y <= viewport.bottom + 12.0 ? 1.0 : 0.0);
    return (topA * botA).clamp(0.0, 1.0);
  }
}

/// Tab 0（默认首页）：无外边框、开放式通透舞台的单设备网关实时路由视图。
/// 左侧按代理类型（Agent）聚合展示，避免单会话抖动与重复卡片；
/// 通过顶栏右侧设备切换器按设备分视角查看「代理节点 ── 轻芽网关枢纽 ── 上游路由」，并通过按需实时流推送调用动效。
class McpLiveRoutingTab extends ConsumerStatefulWidget {
  const McpLiveRoutingTab({
    super.key,
    required this.state,
    this.machine,
    this.liveActive = true,
    this.availableHeight,
    required this.onJumpToServices,
    required this.onJumpToClients,
    required this.onJumpToCalls,
    this.onOpenImport,
  });

  final McpGatewayState state;
  final MCPMachineOverviewItem? machine;
  final bool liveActive;
  final double? availableHeight;
  final VoidCallback onJumpToServices;
  final VoidCallback onJumpToClients;
  final VoidCallback onJumpToCalls;
  final void Function(MCPMachineOverviewItem machine)? onOpenImport;

  @override
  ConsumerState<McpLiveRoutingTab> createState() => _McpLiveRoutingTabState();
}

class _McpLiveRoutingTabState extends ConsumerState<McpLiveRoutingTab>
    with WidgetsBindingObserver {
  McpLiveRoutingWsClient? _liveClient;
  String? _liveClientKey;
  bool _liveConnected = false;
  bool _appForeground = true;
  bool _desktopBackgrounded = false;
  StreamSubscription<DesktopWindowMode>? _desktopModeSub;
  final Map<String, Map<String, MCPLiveCallEvent>> _liveInFlightByMachine = {};
  final Map<String, List<MCPCallSummary>> _liveRecentCallsByMachine = {};
  final Map<String, DateTime> _lastLiveDetailRefreshByMachine = {};
  String _lastHydrateMachineId = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (isQingyaDesktop) {
      final wc = QingyaWindowController.instance;
      _desktopBackgrounded = wc.isBackground;
      _desktopModeSub = wc.modeStream.listen((mode) {
        final nextBg = mode != DesktopWindowMode.normal;
        if (_desktopBackgrounded == nextBg) return;
        _desktopBackgrounded = nextBg;
        if (mounted) {
          _syncLiveConnection(ref.read(activeConnectionProvider));
        }
      });
    }
    _syncLiveConnection(ref.read(activeConnectionProvider), notify: false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _ensureDeviceDetailLoaded();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final nextFg = state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
    if (_appForeground == nextFg) return;
    _appForeground = nextFg;
    _syncLiveConnection(ref.read(activeConnectionProvider));
  }

  @override
  void didUpdateWidget(covariant McpLiveRoutingTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncLiveConnection(ref.read(activeConnectionProvider));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _ensureDeviceDetailLoaded();
    });
  }

  @override
  void dispose() {
    unawaited(_desktopModeSub?.cancel() ?? Future.value());
    WidgetsBinding.instance.removeObserver(this);
    _disconnectLiveClient(notify: false);
    super.dispose();
  }

  MCPMachineOverviewItem? _activeMachine() {
    if (widget.machine != null) return widget.machine;
    final all = collectKnownMcpMachines(
      widget.state,
      allowedMachineIds:
          ref.read(statusRepositoryProvider).authoritativeMachineIds,
    );
    return all.where((m) => m.online).firstOrNull ?? all.firstOrNull;
  }

  void _ensureDeviceDetailLoaded() {
    final m = _activeMachine();
    if (m == null) return;
    if (widget.state.machineDetails.containsKey(m.machineId)) return;
    if (_lastHydrateMachineId == m.machineId) return;
    _lastHydrateMachineId = m.machineId;
    unawaited(
      ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .loadMachineDetail(m.machineId, silent: true),
    );
  }

  List<MCPLiveCallEvent> _sortedLiveInFlightFor(String machineId) {
    final bucket = _liveInFlightByMachine[machineId];
    if (bucket == null || bucket.isEmpty) return const [];
    final now = DateTime.now();
    bucket.removeWhere((_, ev) {
      final started = ev.startedAt ?? ev.at;
      return started != null && now.difference(started).inMinutes >= 10;
    });
    final list = bucket.values.toList()
      ..sort((a, b) {
        final ta = a.startedAt ?? a.at ?? DateTime.fromMillisecondsSinceEpoch(0);
        final tb = b.startedAt ?? b.at ?? DateTime.fromMillisecondsSinceEpoch(0);
        return tb.compareTo(ta);
      });
    return list;
  }

  void _syncLiveConnection(ActiveConnection conn, {bool notify = true}) {
    final active = _activeMachine();
    final shouldConnect = widget.liveActive &&
        _appForeground &&
        !_desktopBackgrounded &&
        conn.canRequestApi &&
        active != null &&
        active.online;

    if (!shouldConnect) {
      _disconnectLiveClient(notify: notify);
      return;
    }

    final targetMachineParam = active.machineId.trim();
    final desiredKey = '${conn.endpointKey}|$targetMachineParam';
    if (_liveClient != null && _liveClientKey == desiredKey) {
      return;
    }

    _disconnectLiveClient(notify: false);
    final factory = ref.read(mcpLiveWsClientFactoryProvider);
    final client = factory(
      baseUrl: conn.baseUrl,
      apiKey: conn.apiKey,
      machineId: targetMachineParam,
    );
    _liveClient = client;
    _liveClientKey = desiredKey;

    client.onConnectionChanged = (connected) {
      if (!mounted || _liveClient != client) return;
      if (_liveConnected == connected) return;
      setState(() {
        _liveConnected = connected;
        if (!connected) {
          _liveInFlightByMachine.clear();
        }
      });
    };
    client.onMachineSnapshot = (snapMid, items) {
      if (!mounted || _liveClient != client) return;
      setState(() {
        if (snapMid.isEmpty || snapMid == '*') {
          _liveInFlightByMachine.clear();
        } else {
          _liveInFlightByMachine.remove(snapMid);
        }
        for (final ev in items) {
          if (ev.callId.isEmpty) continue;
          final mid = ev.machineId.trim().isNotEmpty
              ? ev.machineId.trim()
              : (snapMid != '*' ? snapMid : targetMachineParam);
          if (mid.isEmpty || mid == '*') continue;
          _liveInFlightByMachine.putIfAbsent(mid, () => {})[ev.callId] = ev;
        }
      });
    };
    client.onCallEvent = (ev) {
      if (!mounted || _liveClient != client) return;
      _handleLiveCallEvent(ev, fallbackMachineId: targetMachineParam);
    };
    client.connect();
  }

  void _disconnectLiveClient({bool notify = true}) {
    final client = _liveClient;
    _liveClient = null;
    _liveClientKey = null;
    if (client != null) {
      client.onConnectionChanged = null;
      client.onSnapshot = null;
      client.onMachineSnapshot = null;
      client.onCallEvent = null;
      unawaited(client.dispose());
    }
    final changed = _liveConnected || _liveInFlightByMachine.isNotEmpty;
    _liveConnected = false;
    _liveInFlightByMachine.clear();
    if (notify && changed && mounted) {
      setState(() {});
    }
  }

  void _handleLiveCallEvent(
    MCPLiveCallEvent ev, {
    required String fallbackMachineId,
  }) {
    final mid = ev.machineId.trim().isNotEmpty
        ? ev.machineId.trim()
        : (fallbackMachineId != '*' ? fallbackMachineId : '');
    if (mid.isEmpty) return;

    if (ev.isStarted) {
      setState(() {
        _liveInFlightByMachine.putIfAbsent(mid, () => {})[ev.callId] = ev;
      });
      final detail = widget.state.detailFor(mid);
      final evIdentity = _resolveAgentIdentity(
        clientKind: ev.clientKind,
        clientName: ev.clientName,
      );
      final hasAgent = detail?.activeSessions.any(
            (s) =>
                _resolveAgentIdentity(
                  clientKind: s.clientKind,
                  clientName: s.clientName,
                ).key ==
                evIdentity.key,
          ) ??
          false;
      final now = DateTime.now();
      final lastRefresh = _lastLiveDetailRefreshByMachine[mid];
      final cooledDown = lastRefresh == null ||
          now.difference(lastRefresh) > const Duration(seconds: 2);
      if (!hasAgent && cooledDown) {
        _lastLiveDetailRefreshByMachine[mid] = now;
        unawaited(
          ref
              .read(mcpGatewayRepositoryProvider.notifier)
              .loadMachineDetail(mid, silent: true),
        );
      }
      return;
    }

    final summary = ev.toCallSummary();
    setState(() {
      _liveInFlightByMachine[mid]?.remove(ev.callId);
      final list = _liveRecentCallsByMachine.putIfAbsent(mid, () => []);
      list.removeWhere((c) => c.callId == summary.callId);
      list.insert(0, summary);
      if (list.length > 24) {
        list.removeRange(24, list.length);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<ActiveConnection>(activeConnectionProvider, (prev, next) {
      if (prev?.endpointKey != next.endpointKey) {
        _syncLiveConnection(next);
      }
    });

    final c = context.qingya;
    final desktopEdit = isMcpDesktopEditMode(context);
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final activeMachine = _activeMachine();
    final scopedMachines = activeMachine == null
        ? const <MCPMachineOverviewItem>[]
        : [activeMachine];
    final busy = widget.state.busyHint != null;

    final activeDetail =
        activeMachine == null ? null : widget.state.detailFor(activeMachine.machineId);
    final activeSummary = activeDetail?.summary ?? activeMachine?.summary;

    final serviceIds = <String>{
      for (final u
          in widget.state.config?.upstreams ?? const <MCPUpstreamTemplate>[])
        u.serviceId,
      for (final u
          in activeDetail?.override.localUpstreams ??
              const <MCPUpstreamTemplate>[])
        u.serviceId,
      for (final r in activeDetail?.upstreams ?? const <MCPUpstreamRuntime>[])
        r.serviceId,
    };

    final hasClientStatuses =
        activeDetail != null && activeDetail.clientStatuses.isNotEmpty;
    final configuredClientsTotal = hasClientStatuses
        ? activeDetail.clientStatuses.where((e) => e.configured).length
        : 0;
    final pendingSessions = activeSummary?.pendingSyncSessions ?? 0;
    final showOnboarding = serviceIds.isEmpty ||
        (hasClientStatuses && configuredClientsTotal == 0);

    final showErrorBanner = activeMachine != null &&
        activeSummary != null &&
        activeSummary.lastError.isNotEmpty;

    Widget buildRoutingCard({double? cardAvailableHeight}) {
      if (activeMachine == null) {
        return McpLiveRoutingCard(
          state: widget.state,
          machine: null,
          liveActive: widget.liveActive,
          liveConnected: false,
          liveInFlight: const [],
          liveRecentCalls: const [],
          showDeviceBadge: false,
          availableHeight: cardAvailableHeight,
          onJumpToClients: widget.onJumpToClients,
          onJumpToCalls: widget.onJumpToCalls,
        );
      }
      return McpLiveRoutingCard(
        key: ValueKey('routing_card_${activeMachine.machineId}'),
        state: widget.state,
        machine: activeMachine,
        liveActive: widget.liveActive,
        liveConnected: _liveConnected && activeMachine.online,
        liveInFlight: _sortedLiveInFlightFor(activeMachine.machineId),
        liveRecentCalls:
            _liveRecentCallsByMachine[activeMachine.machineId] ?? const [],
        showDeviceBadge: false,
        availableHeight: cardAvailableHeight,
        onJumpToClients: widget.onJumpToClients,
        onJumpToCalls: widget.onJumpToCalls,
        onOpenImport: widget.onOpenImport == null
            ? null
            : () => widget.onOpenImport!(activeMachine),
      );
    }

    final topBanners = <Widget>[
      if (!desktopEdit) ...[
        const McpDesktopOnlyHintCard(
          compact: true,
          title: '手机端为快捷控台',
          subtitle: '可查看实时路由、开关服务与回放调用；一键导入、新建服务与接入客户端请在桌面端操作。',
        ),
        const SizedBox(height: 12),
      ],
      if (activeMachine != null && pendingSessions > 0) ...[
        McpPendingSyncBanner(
          pendingSessions: pendingSessions,
          machineLabel: activeMachine.machineName,
          busy: busy,
          onFlush: () =>
              unawaited(repo.flushPrefixCache(activeMachine.machineId)),
        ),
        const SizedBox(height: 12),
      ],
    ];

    final bottomBanners = <Widget>[
      if (showErrorBanner) ...[
        const SizedBox(height: 10),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: c.confirmSoft,
            borderRadius: BorderRadius.circular(QingyaRadius.md),
          ),
          child: Row(
            children: [
              Icon(
                Icons.error_outline_rounded,
                size: 16,
                color: c.confirm,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  activeSummary.lastError,
                  style: TextStyle(fontSize: 12.5, color: c.confirm),
                ),
              ),
            ],
          ),
        ),
      ],
      // 底部无边框建筑感遥测指标带（聚焦当前选中设备，贴合视口底缘）
      if (scopedMachines.isNotEmpty) ...[
        const SizedBox(height: 10),
        _BorderlessTelemetryLedger(
          state: widget.state,
          machines: scopedMachines,
          serviceCount: serviceIds.length,
          onTapServices: widget.onJumpToServices,
        ),
      ],
      // 无边框轻量上手引导条
      if (showOnboarding && activeMachine != null) ...[
        const SizedBox(height: 14),
        _LiveRoutingQuickStart(
          hasServices: serviceIds.isNotEmpty,
          hasConfiguredClients: configuredClientsTotal > 0,
          desktopEdit: desktopEdit,
          machineOnline: activeMachine.online,
          onTapImport: widget.onOpenImport == null
              ? null
              : () => widget.onOpenImport!(activeMachine),
          onTapServices: widget.onJumpToServices,
          onTapClients: widget.onJumpToClients,
        ),
      ],
    ];

    final minLockedHeight = 450.0 +
        (!desktopEdit ? 66.0 : 0.0) +
        (activeMachine != null && pendingSessions > 0 ? 64.0 : 0.0) +
        (showErrorBanner ? 52.0 : 0.0) +
        (showOnboarding && activeMachine != null ? 104.0 : 0.0);

    return LayoutBuilder(
      builder: (context, constraints) {
        final lockStage = constraints.hasBoundedHeight &&
            constraints.maxWidth >= 640 &&
            constraints.maxHeight >= minLockedHeight;
        if (lockStage) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ...topBanners,
              Expanded(
                child: buildRoutingCard(
                  cardAvailableHeight: constraints.maxHeight,
                ),
              ),
              ...bottomBanners,
            ],
          );
        }

        final naturalColumn = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ...topBanners,
            buildRoutingCard(cardAvailableHeight: widget.availableHeight),
            ...bottomBanners,
          ],
        );

        if (constraints.hasBoundedHeight) {
          return SingleChildScrollView(
            physics: qingyaScrollPhysics(),
            child: naturalColumn,
          );
        }
        return naturalColumn;
      },
    );
  }
}

/// 单台设备的无边框开放式实时路由舞台：设备状态顶栏 + 全幅渐隐点阵拓扑画布 + 单条最新调用摘要条。
class McpLiveRoutingCard extends ConsumerStatefulWidget {
  const McpLiveRoutingCard({
    super.key,
    required this.state,
    required this.machine,
    this.liveActive = true,
    required this.liveConnected,
    required this.liveInFlight,
    required this.liveRecentCalls,
    this.showDeviceBadge = true,
    this.availableHeight,
    required this.onJumpToClients,
    required this.onJumpToCalls,
    this.onOpenImport,
  });

  final McpGatewayState state;
  final MCPMachineOverviewItem? machine;
  final bool liveActive;
  final bool liveConnected;
  final List<MCPLiveCallEvent> liveInFlight;
  final List<MCPCallSummary> liveRecentCalls;
  final bool showDeviceBadge;
  final double? availableHeight;
  final VoidCallback onJumpToClients;
  final VoidCallback onJumpToCalls;
  final VoidCallback? onOpenImport;

  @override
  ConsumerState<McpLiveRoutingCard> createState() => _McpLiveRoutingCardState();
}

class _McpLiveRoutingCardState extends ConsumerState<McpLiveRoutingCard>
    with SingleTickerProviderStateMixin {
  static const int _denseThreshold = 6;
  static const String _dormantGroupKey = '__dormant_targets_group__';

  late final McpRoutingAnimationClock _clock;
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
  final _ScrollAwareRoutingCache _curveCache = _ScrollAwareRoutingCache();
  late final Listenable _dynamicRepaintListenable;

  final GlobalKey _canvasKey = GlobalKey();
  final GlobalKey _hubKey = GlobalKey();
  final GlobalKey _leftViewportKey = GlobalKey();
  final GlobalKey _rightViewportKey = GlobalKey();
  final GlobalKey _leftScrollViewKey = GlobalKey();
  final GlobalKey _rightScrollViewKey = GlobalKey();
  final Map<String, GlobalKey> _leftKeys = {};
  final Map<String, GlobalKey> _rightKeys = {};
  final Set<String> _expandedProjects = {};

  bool _showDormantTargets = false;
  String? _hoveredClientId;
  String? _hoveredTargetId;

  _RoutingPulse? _activePulse;
  MCPCallSummary? _focusedCall;
  String? _lastSeenCallId;
  int _replayCursor = 0;
  DateTime? _lastReplayTapAt;

  // 已测量的画布局部锚点与视口矩形，用于零延迟滚动跟踪与弧面分布接线。
  _MeasuredGeometry _geometry = const _MeasuredGeometry.empty();
  bool _measureScheduled = false;
  bool _hasActiveInFlight = false;

  @override
  void initState() {
    super.initState();
    _clock = McpRoutingAnimationClock();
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
        if (mounted) _syncAnimationTicker();
      });
      _desktopFocusSub = wc.focusStream.listen((focused) {
        if (_desktopFocused == focused) return;
        _desktopFocused = focused;
        _lastTickElapsed = null;
      });
    }
    final initialCalls = _mergedRecentCalls();
    if (initialCalls.isNotEmpty) {
      _lastSeenCallId = initialCalls.first.callId;
    }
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
    final hasInteractivePulse = _activePulse != null && _clock.isPulseActive;
    final minInterval = (!hasInteractivePulse &&
            isQingyaDesktop &&
            !_desktopFocused)
        ? QingyaMotion.unfocusedFrameInterval
        : QingyaMotion.ambientFrameInterval;
    if (dt < minInterval) return;
    _lastTickElapsed = elapsed;
    final pulseFinished = _clock.advance(dt);
    if (pulseFinished && mounted) {
      setState(() => _activePulse = null);
      _syncAnimationTicker();
    }
  }

  void _syncAnimationTicker() {
    if (!mounted) return;
    final reduced = QingyaMotion.isReduced(context);
    final visible = ShellBranchScope.isVisibleOf(context) && widget.liveActive;
    final tickerEnabled = TickerMode.valuesOf(context).enabled;
    final hasMotion =
        _hasActiveInFlight || (_activePulse != null && _clock.isPulseActive);
    final shouldRun = !reduced &&
        visible &&
        tickerEnabled &&
        !_desktopBackgrounded &&
        hasMotion;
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

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnimationTicker();
  }

  List<MCPCallSummary> _mergedRecentCalls() {
    final persisted = _machineCallsFor(widget.state, widget.machine);
    final seen = <String>{};
    return [
      for (final c in widget.liveRecentCalls)
        if (seen.add(c.callId)) c,
      for (final c in persisted)
        if (seen.add(c.callId)) c,
    ];
  }

  @override
  void didUpdateWidget(covariant McpLiveRoutingCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final machineSwitched =
        oldWidget.machine?.machineId != widget.machine?.machineId;
    if (machineSwitched) {
      _focusedCall = null;
      _replayCursor = 0;
      _showDormantTargets = false;
      _hoveredClientId = null;
      _hoveredTargetId = null;
      final calls = _mergedRecentCalls();
      _lastSeenCallId = calls.isNotEmpty ? calls.first.callId : null;
      _activePulse = null;
      _clock.clearPulse();
      if (_leftScrollCtrl.positions.length == 1) {
        _leftScrollCtrl.jumpTo(0);
      }
      if (_rightScrollCtrl.positions.length == 1) {
        _rightScrollCtrl.jumpTo(0);
      }
    } else {
      final calls = _mergedRecentCalls();
      if (calls.isNotEmpty && calls.first.callId != _lastSeenCallId) {
        final hadPrev = _lastSeenCallId != null ||
            widget.liveRecentCalls.length > oldWidget.liveRecentCalls.length;
        _lastSeenCallId = calls.first.callId;
        if (hadPrev) {
          final vm = _buildViewModel(
            widget.state,
            widget.machine,
            liveInFlight: widget.liveInFlight,
            liveRecentCalls: widget.liveRecentCalls,
          );
          _triggerPulse(calls.first, vm);
        }
      }
    }
    _syncAnimationTicker();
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
    final canvasObj = _canvasKey.currentContext?.findRenderObject();
    if (canvasObj is! RenderBox || !canvasObj.hasSize) return;
    final canvasOrigin = canvasObj.localToGlobal(Offset.zero);

    Rect? measureRect(GlobalKey key) {
      final obj = key.currentContext?.findRenderObject();
      if (obj is RenderBox && obj.hasSize) {
        final tl = obj.localToGlobal(Offset.zero) - canvasOrigin;
        return tl & obj.size;
      }
      return null;
    }

    Offset? hubCenter;
    double hubRadius = 36;
    final hubObj = _hubKey.currentContext?.findRenderObject();
    if (hubObj is RenderBox && hubObj.hasSize) {
      final topLeft = hubObj.localToGlobal(Offset.zero) - canvasOrigin;
      hubCenter = Offset(
        topLeft.dx + hubObj.size.width / 2,
        topLeft.dy + hubObj.size.height / 2,
      );
      hubRadius = hubObj.size.width / 2;
    }

    final left = <String, Offset>{};
    for (final e in _leftKeys.entries) {
      final obj = e.value.currentContext?.findRenderObject();
      if (obj is RenderBox && obj.hasSize) {
        final topLeft = obj.localToGlobal(Offset.zero) - canvasOrigin;
        left[e.key] = Offset(
          topLeft.dx + obj.size.width,
          topLeft.dy + obj.size.height / 2,
        );
      }
    }

    final right = <String, Offset>{};
    for (final e in _rightKeys.entries) {
      final obj = e.value.currentContext?.findRenderObject();
      if (obj is RenderBox && obj.hasSize) {
        final topLeft = obj.localToGlobal(Offset.zero) - canvasOrigin;
        right[e.key] = Offset(
          topLeft.dx,
          topLeft.dy + obj.size.height / 2,
        );
      }
    }

    final leftOffset = _leftScrollCtrl.positions.length == 1
        ? _leftScrollCtrl.positions.first.pixels
        : 0.0;
    final rightOffset = _rightScrollCtrl.positions.length == 1
        ? _rightScrollCtrl.positions.first.pixels
        : 0.0;

    final next = _MeasuredGeometry(
      hubCenter: hubCenter,
      hubRadius: hubRadius,
      leftViewportRect: measureRect(_leftViewportKey),
      rightViewportRect: measureRect(_rightViewportKey),
      leftScrollOffset: leftOffset,
      rightScrollOffset: rightOffset,
      leftPorts: left,
      rightPorts: right,
    );
    if (!next.closeTo(_geometry)) {
      setState(() => _geometry = next);
    }
  }

  void _triggerPulse(MCPCallSummary call, _LiveRoutingViewModel vm) {
    final clientId = _matchClientIdForCall(call, vm.clients);
    final rawTargetId = _matchTargetIdForCall(call, vm.targets);
    final isError = call.status == kMCPCallStatusToolError ||
        call.status == kMCPCallStatusFailed;
    final isBlocked = call.status == kMCPCallStatusBlocked;

    final pulse = _RoutingPulse(
      call: call,
      clientNodeId: clientId,
      targetNodeId: rawTargetId,
      isError: isError,
      isBlocked: isBlocked,
    );

    if (QingyaMotion.isReduced(context)) {
      _clock.clearPulse();
      setState(() {
        _focusedCall = call;
        _activePulse = pulse;
      });
      _syncAnimationTicker();
      return;
    }

    setState(() {
      _focusedCall = call;
      _activePulse = pulse;
    });
    _clock.startPulse();
    _syncAnimationTicker();
  }

  void _replayRecentCall(_LiveRoutingViewModel vm) {
    if (vm.recentCalls.isEmpty) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(content: Text('当前设备暂无可回放的近期调用')),
        );
      return;
    }
    final now = DateTime.now();
    final rapidTap = _lastReplayTapAt != null &&
        now.difference(_lastReplayTapAt!) < const Duration(seconds: 8);
    if (rapidTap && vm.recentCalls.length > 1) {
      _replayCursor = (_replayCursor + 1) % math.min(vm.recentCalls.length, 4);
    } else {
      _replayCursor = 0;
    }
    _lastReplayTapAt = now;
    _triggerPulse(vm.recentCalls[_replayCursor], vm);
  }

  void _openServiceDetail(_ServiceNodeData service) {
    final m = widget.machine;
    if (m == null) return;
    unawaited(
      showMcpServiceDetailSheet(
        context,
        machineId: m.machineId,
        machineName: m.machineName,
        serviceId: service.serviceId,
        upstreamId: service.upstreamId,
        isLocalOnly: service.isLocalOnly,
        machineOnline: m.online,
      ),
    );
  }

  void _openClientAgentDetail(_ClientNodeData client) {
    final m = widget.machine;
    if (m == null) return;
    final sessions = client.rawSessions;
    if (sessions.length <= 1) {
      final sess = sessions.isNotEmpty
          ? sessions.first
          : MCPActiveSession(
              sessionId: client.id,
              clientName: client.title,
              clientKind: client.clientKind,
              projectId: client.projectId,
              inFlightCalls: client.inFlight ? 1 : 0,
              pendingSync: client.pendingSync,
              toolCount: client.toolCount,
            );
      unawaited(
        showMcpSessionDetailSheet(
          context,
          machineId: m.machineId,
          machineName: m.machineName,
          session: sess,
          projectName: client.projectName,
          projectColor: client.projectColor,
        ),
      );
      return;
    }

    final projectsById = <String, MCPProject>{
      for (final p in widget.state.config?.projects ?? const <MCPProject>[])
        p.id: p,
    };
    unawaited(
      showQingyaAdaptiveSheet<void>(
        context: context,
        desktopMaxWidth: 500,
        builder: (ctx) {
          final c = ctx.qingya;
          return SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 22),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    AgentIcon(
                      agent: client.agentSlug,
                      size: 16,
                      framed: true,
                      frameSize: 28,
                      borderRadius: 7,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            client.title,
                            style: TextStyle(
                              fontSize: 15.5,
                              fontWeight: FontWeight.w700,
                              color: c.textPrimary,
                            ),
                          ),
                          Text(
                            '${m.machineName} · 当前聚合 ${sessions.length} 条活跃连接',
                            style: TextStyle(
                              fontSize: 12,
                              color: c.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: '关闭',
                      onPressed: () => Navigator.of(ctx).pop(),
                      icon: const Icon(Icons.close_rounded, size: 18),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                for (var i = 0; i < sessions.length; i++) ...[
                  if (i > 0) const SizedBox(height: 8),
                  Builder(
                    builder: (_) {
                      final s = sessions[i];
                      final proj = s.projectId.isNotEmpty
                          ? projectsById[s.projectId]
                          : null;
                      final projName = proj != null
                          ? (proj.name.isNotEmpty ? proj.name : proj.id)
                          : s.projectId;
                      final tokenHint = s.tokenSuffix.trim().isNotEmpty
                          ? s.tokenSuffix.trim()
                          : (s.sessionId.length > 4
                              ? '···${s.sessionId.substring(s.sessionId.length - 4)}'
                              : s.sessionId);
                      return Material(
                        color: c.surfaceSubtle.withValues(alpha: 0.65),
                        borderRadius: BorderRadius.circular(QingyaRadius.md),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(QingyaRadius.md),
                          onTap: () {
                            Navigator.of(ctx).pop();
                            unawaited(
                              showMcpSessionDetailSheet(
                                context,
                                machineId: m.machineId,
                                machineName: m.machineName,
                                session: s,
                                projectName: projName,
                                projectColor: proj != null
                                    ? parseMcpHexColor(proj.color)
                                    : null,
                              ),
                            );
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 10,
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        projName.isNotEmpty
                                            ? projName
                                            : '全局路由',
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w600,
                                          color: c.textPrimary,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        '$tokenHint · ${s.toolCount} 工具',
                                        style: qingyaMonoStyle(
                                          size: 11,
                                          color: c.textTertiary,
                                          tabular: false,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                if (s.pendingSync) ...[
                                  McpTagPill(
                                    label: '待更新',
                                    color: c.working,
                                    background: c.workingSoft,
                                  ),
                                  const SizedBox(width: 6),
                                ],
                                Icon(
                                  Icons.chevron_right_rounded,
                                  size: 16,
                                  color: c.textTertiary,
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }

  bool _isActiveTarget(_TargetNodeData target) {
    if (target is _ServiceNodeData) {
      return target.liveCall != null ||
          target.isRunning ||
          target.isFailed ||
          target.lastCall != null;
    }
    final group = target as _ProjectGroupNodeData;
    return group.liveCall != null ||
        group.members.any((m) => m.isRunning || m.isFailed || m.lastCall != null);
  }

  String? _mapDisplayTargetId(
    String? rawId,
    List<_TargetNodeData> visibleTargets,
    List<_TargetNodeData> foldedDormantTargets,
  ) {
    if (rawId == null) return null;
    if (visibleTargets.any((t) => t.id == rawId)) return rawId;
    if (foldedDormantTargets.any((t) => t.id == rawId)) return _dormantGroupKey;
    return visibleTargets.isNotEmpty ? visibleTargets.first.id : null;
  }

  /// 构建左右独立轻滚通道：内容未超一屏时垂直居中，超出时平滑独立滚动并带边缘渐隐遮罩。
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
    final vm = _buildViewModel(
      widget.state,
      widget.machine,
      liveInFlight: widget.liveInFlight,
      liveRecentCalls: widget.liveRecentCalls,
    );

    final activeTargets = <_TargetNodeData>[
      for (final t in vm.targets)
        if (_isActiveTarget(t)) t,
    ];
    final dormantTargets = <_TargetNodeData>[
      for (final t in vm.targets)
        if (!_isActiveTarget(t)) t,
    ];
    // 当存在活跃服务且上游节点超过阈值时，将未激活/休眠上游折入底部可展开分组，保持舞台聚焦
    final canFoldDormant = activeTargets.isNotEmpty &&
        dormantTargets.isNotEmpty &&
        vm.targets.length > _denseThreshold;
    final dormantFolded = canFoldDormant && !_showDormantTargets;
    final visibleTargets = !canFoldDormant
        ? vm.targets
        : (dormantFolded ? activeTargets : [...activeTargets, ...dormantTargets]);
    final foldedDormantTargets =
        dormantFolded ? dormantTargets : const <_TargetNodeData>[];

    final footerCall = _focusedCall ??
        (vm.recentCalls.isNotEmpty ? vm.recentCalls.first : null);

    // 清理不再存在的 GlobalKey，防止长期运行残留
    final activeLeftIds = {
      if (vm.clients.isEmpty) '_empty' else ...vm.clients.map((e) => e.id),
    };
    _leftKeys.removeWhere((k, _) => !activeLeftIds.contains(k));
    final activeRightIds = {
      if (visibleTargets.isEmpty && !dormantFolded)
        '_empty'
      else ...[
        ...visibleTargets.map((e) => e.id),
        if (dormantFolded) _dormantGroupKey,
      ],
    };
    _rightKeys.removeWhere((k, _) => !activeRightIds.contains(k));

    return LayoutBuilder(
      builder: (context, constraints) {
        final useHorizontalGraph = constraints.maxWidth >= 640;
        final lockedStage =
            useHorizontalGraph && constraints.hasBoundedHeight;

        final Widget topologyBody;
        if (useHorizontalGraph) {
          topologyBody = _buildHorizontalTopology(
            context,
            c,
            vm,
            visibleTargets,
            activeTargets.length,
            dormantTargets,
            foldedDormantTargets,
            canFoldDormant: canFoldDormant,
            dormantFolded: dormantFolded,
            lockedStage: lockedStage,
            maxWidth: constraints.maxWidth,
            stageBoundedHeight: lockedStage ? constraints.maxHeight : null,
          );
        } else {
          topologyBody = _buildVerticalTopology(
            context,
            c,
            vm,
            visibleTargets,
            activeTargets.length,
            dormantTargets,
            canFoldDormant: canFoldDormant,
            dormantFolded: dormantFolded,
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 1. 开放式设备状态顶栏：连接状态徽章 + 实时通道 + 可复制地址 + 回放触发器
            _buildTopRibbon(context, c, vm),
            const SizedBox(height: 10),
            _FadingHairline(color: c.divider),

            // 2. 全幅无边框光学路由拓扑主画布（静层点阵轨道缓存 + 弧面分流光纤 + 左右独立轻滚）
            if (lockedStage)
              Expanded(child: topologyBody)
            else
              topologyBody,

            // 3. 底部开放式信号状态条（单条实时追踪摘要 + 查看完整日志）
            _FadingHairline(color: c.divider),
            const SizedBox(height: 8),
            _buildSignalStrip(context, c, vm, footerCall),
          ],
        );
      },
    );
  }

  Widget _buildTopRibbon(
    BuildContext context,
    QingyaPalette c,
    _LiveRoutingViewModel vm,
  ) {
    final connectedCount = vm.clients.length;
    final online = vm.machineOnline;
    final running = vm.gatewayRunning;

    final liveTeal = _routingOpticalTeal(c);
    final liveTealBg = liveTeal.withValues(alpha: c.isDark ? 0.16 : 0.11);

    final Color badgeFg;
    final Color badgeBg;
    final String badgeText;
    final bool glowing;
    if (widget.machine == null) {
      badgeFg = c.textTertiary;
      badgeBg = c.surfaceSubtle;
      badgeText = '未接入';
      glowing = false;
    } else if (!online) {
      badgeFg = c.textTertiary;
      badgeBg = c.surfaceSubtle;
      badgeText = '设备离线';
      glowing = false;
    } else if (!running) {
      badgeFg = vm.hasPortConflict ? c.confirm : c.working;
      badgeBg = vm.hasPortConflict ? c.confirmSoft : c.workingSoft;
      badgeText = mcpGatewayStateLabel(vm.gatewayState);
      glowing = false;
    } else if (connectedCount > 0) {
      badgeFg = liveTeal;
      badgeBg = liveTealBg;
      badgeText = '$connectedCount 已连接';
      glowing = true;
    } else {
      badgeFg = c.textSecondary;
      badgeBg = c.surfaceSubtle;
      badgeText = '0 已连接';
      glowing = false;
    }

    final statusPill = Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: badgeBg,
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _SignalStatusDot(color: badgeFg, glowing: glowing, size: 7),
          const SizedBox(width: 6),
          Text(
            badgeText,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: badgeFg,
              fontFeatures: kTabularFigures,
              height: 1.1,
            ),
          ),
        ],
      ),
    );

    final liveStreamPill = widget.liveConnected
        ? Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            decoration: BoxDecoration(
              color: liveTealBg,
              borderRadius: BorderRadius.circular(QingyaRadius.pill),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _SignalStatusDot(color: liveTeal, glowing: true, size: 6),
                const SizedBox(width: 5),
                Text(
                  '实时',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: liveTeal,
                    height: 1.1,
                  ),
                ),
              ],
            ),
          )
        : null;

    final inFlightPill = vm.inFlightCount > 0
        ? Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            decoration: BoxDecoration(
              color: c.primarySoft,
              borderRadius: BorderRadius.circular(QingyaRadius.pill),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _SignalStatusDot(color: c.primary, glowing: true, size: 6.5),
                const SizedBox(width: 6),
                Text(
                  '${vm.inFlightCount} 路调用中',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: c.primary,
                    fontFeatures: kTabularFigures,
                    height: 1.1,
                  ),
                ),
              ],
            ),
          )
        : null;

    final endpointPill = Tooltip(
      message: '点击复制网关地址',
      child: Material(
        color: c.isDark
            ? c.card.withValues(alpha: 0.72)
            : c.card.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
        child: InkWell(
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
          onTap: () => copyMcpText(context, '网关地址', vm.endpointUrl),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5.5),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(QingyaRadius.pill),
              boxShadow: c.isDark
                  ? null
                  : const [
                      BoxShadow(
                        color: Color(0x090E0E0F),
                        blurRadius: 6,
                        offset: Offset(0, 1),
                      ),
                    ],
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.link_rounded,
                  size: 13.5,
                  color: c.textTertiary,
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    vm.endpointUrl,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: qingyaMonoStyle(
                      size: 11.5,
                      color: c.textSecondary,
                      tabular: false,
                    ),
                  ),
                ),
                const SizedBox(width: 7),
                Icon(Icons.copy_rounded, size: 12.5, color: c.textTertiary),
              ],
            ),
          ),
        ),
      ),
    );

    final replayBtn = _OpenActionPill(
      label: '回放最近调用',
      icon: Icons.play_arrow_rounded,
      enabled: vm.recentCalls.isNotEmpty,
      onTap: () => _replayRecentCall(vm),
    );

    final devicePill = (widget.showDeviceBadge && widget.machine != null)
        ? Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: c.isDark
                  ? c.card.withValues(alpha: 0.78)
                  : c.card.withValues(alpha: 0.96),
              borderRadius: BorderRadius.circular(QingyaRadius.pill),
              border: Border.all(
                color: c.hairline.withValues(alpha: 0.65),
                width: 0.75,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.computer_rounded,
                  size: 13,
                  color: online ? c.textSecondary : c.textTertiary,
                ),
                const SizedBox(width: 6),
                Text(
                  widget.machine!.machineName,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: online ? c.textPrimary : c.textTertiary,
                    height: 1.1,
                  ),
                ),
              ],
            ),
          )
        : null;

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 560;
        final leftGroup = Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (devicePill != null) devicePill,
            statusPill,
            if (liveStreamPill != null) liveStreamPill,
            if (inFlightPill != null) inFlightPill,
            ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: compact ? constraints.maxWidth : 300,
              ),
              child: endpointPill,
            ),
          ],
        );

        if (compact) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              leftGroup,
              const SizedBox(height: 10),
              replayBtn,
            ],
          );
        }

        return Row(
          children: [
            Expanded(child: leftGroup),
            const SizedBox(width: 12),
            replayBtn,
          ],
        );
      },
    );
  }

  /// 计算悬停 / 脉冲 / 实时在途调用的聚光高亮节点集合（联动客户端 <-> 服务 & 项目 & 休眠分组）。
  ({
    Set<String> focusLeft,
    Set<String> focusRight,
    Set<String> liveLeft,
    Set<String> liveRight,
    bool hasSpotlight,
    String? hubCalloutTool,
    String? hubCalloutMeta,
    Color? hubCalloutColor,
  }) _resolveSpotlight(
    QingyaPalette c,
    _LiveRoutingViewModel vm,
    List<_TargetNodeData> visibleTargets,
    List<_TargetNodeData> foldedDormantTargets,
  ) {
    final focusLeft = <String>{};
    final focusRight = <String>{};
    final liveLeft = <String>{};
    final liveRight = <String>{};
    for (final ev in vm.liveInFlight) {
      final cid = _matchClientIdForLiveEvent(ev, vm.clients);
      final rawTid = _matchTargetIdForLiveEvent(ev, vm.targets);
      final tid = _mapDisplayTargetId(rawTid, visibleTargets, foldedDormantTargets);
      if (cid != null) liveLeft.add(cid);
      if (tid != null) liveRight.add(tid);
    }

    String? calloutTool;
    String? calloutMeta;
    Color? calloutColor;

    final pulse = _activePulse;
    if (pulse != null) {
      if (pulse.clientNodeId != null) focusLeft.add(pulse.clientNodeId!);
      final mappedTarget = _mapDisplayTargetId(
        pulse.targetNodeId,
        visibleTargets,
        foldedDormantTargets,
      );
      if (mappedTarget != null) focusRight.add(mappedTarget);
      calloutTool = _compactToolName(pulse.call.toolName, pulse.call.upstreamId);
      calloutMeta = pulse.call.durationMs > 0
          ? formatDurationMs(pulse.call.durationMs)
          : mcpCallStatusLabel(pulse.call.status);
      calloutColor = _pulseAccentFor(c);
      return (
        focusLeft: focusLeft,
        focusRight: focusRight,
        liveLeft: liveLeft,
        liveRight: liveRight,
        hasSpotlight: true,
        hubCalloutTool: calloutTool,
        hubCalloutMeta: calloutMeta,
        hubCalloutColor: calloutColor,
      );
    }

    if (_hoveredClientId != null) {
      focusLeft.add(_hoveredClientId!);
      final client =
          vm.clients.where((e) => e.id == _hoveredClientId).firstOrNull;
      if (client != null) {
        for (final pid in client.projectIds) {
          if (pid.isNotEmpty) {
            final mapped = _mapDisplayTargetId(
              'project:$pid',
              visibleTargets,
              foldedDormantTargets,
            );
            if (mapped != null) focusRight.add(mapped);
          }
        }
        if (client.liveCall != null) {
          final rawTargetId =
              _matchTargetIdForLiveEvent(client.liveCall!, vm.targets);
          final targetId = _mapDisplayTargetId(
            rawTargetId,
            visibleTargets,
            foldedDormantTargets,
          );
          if (targetId != null) focusRight.add(targetId);
          calloutTool = _compactToolName(
            client.liveCall!.toolName,
            client.liveCall!.upstreamId,
          );
          calloutMeta = '执行中';
          calloutColor = c.primary;
        } else if (client.lastCall != null) {
          final rawTargetId = _matchTargetIdForCall(client.lastCall!, vm.targets);
          final targetId = _mapDisplayTargetId(
            rawTargetId,
            visibleTargets,
            foldedDormantTargets,
          );
          if (targetId != null) focusRight.add(targetId);
          calloutTool = _compactToolName(
            client.lastCall!.toolName,
            client.lastCall!.upstreamId,
          );
          calloutMeta = client.lastCall!.durationMs > 0
              ? formatDurationMs(client.lastCall!.durationMs)
              : null;
          calloutColor = c.primary;
        }
      }
      return (
        focusLeft: focusLeft,
        focusRight: focusRight,
        liveLeft: liveLeft,
        liveRight: liveRight,
        hasSpotlight: true,
        hubCalloutTool: calloutTool,
        hubCalloutMeta: calloutMeta,
        hubCalloutColor: calloutColor,
      );
    }

    if (_hoveredTargetId == _dormantGroupKey &&
        foldedDormantTargets.isNotEmpty) {
      focusRight.add(_dormantGroupKey);
      for (final client in vm.clients) {
        final matchesProject = foldedDormantTargets.any(
          (t) =>
              t is _ProjectGroupNodeData &&
              client.projectIds.contains(t.projectId),
        );
        if (matchesProject) focusLeft.add(client.id);
      }
      return (
        focusLeft: focusLeft,
        focusRight: focusRight,
        liveLeft: liveLeft,
        liveRight: liveRight,
        hasSpotlight: true,
        hubCalloutTool: '休眠待命',
        hubCalloutMeta: '${foldedDormantTargets.length} 项服务',
        hubCalloutColor: c.textSecondary,
      );
    }

    if (_hoveredTargetId != null) {
      focusRight.add(_hoveredTargetId!);
      final target =
          visibleTargets.where((t) => t.id == _hoveredTargetId).firstOrNull;
      if (target != null) {
        for (final client in vm.clients) {
          final matchesProject = target is _ProjectGroupNodeData &&
              client.projectIds.contains(target.projectId);
          final matchesLive = client.liveCall != null &&
              _matchTargetIdForLiveEvent(client.liveCall!, visibleTargets) ==
                  target.id;
          final matchesCall = client.lastCall != null &&
              _matchTargetIdForCall(client.lastCall!, visibleTargets) ==
                  target.id;
          if (matchesProject || matchesLive || matchesCall) {
            focusLeft.add(client.id);
          }
        }
        if (target is _ServiceNodeData && target.liveCall != null) {
          calloutTool = _compactToolName(
            target.liveCall!.toolName,
            target.upstreamId,
          );
          calloutMeta = '执行中';
          calloutColor = c.primary;
        } else if (target is _ServiceNodeData && target.lastCall != null) {
          calloutTool = _compactToolName(
            target.lastCall!.toolName,
            target.upstreamId,
          );
          calloutMeta = target.lastCall!.durationMs > 0
              ? formatDurationMs(target.lastCall!.durationMs)
              : null;
          calloutColor = c.primary;
        }
      }
      return (
        focusLeft: focusLeft,
        focusRight: focusRight,
        liveLeft: liveLeft,
        liveRight: liveRight,
        hasSpotlight: true,
        hubCalloutTool: calloutTool,
        hubCalloutMeta: calloutMeta,
        hubCalloutColor: calloutColor,
      );
    }

    if (vm.liveInFlight.isNotEmpty) {
      final top = vm.liveInFlight.first;
      final short = _compactToolName(top.toolName, top.upstreamId);
      calloutTool = vm.liveInFlight.length > 1
          ? '$short +${vm.liveInFlight.length - 1}'
          : short;
      calloutMeta = '执行中';
      calloutColor = c.primary;
    }

    return (
      focusLeft: focusLeft,
      focusRight: focusRight,
      liveLeft: liveLeft,
      liveRight: liveRight,
      hasSpotlight: false,
      hubCalloutTool: calloutTool,
      hubCalloutMeta: calloutMeta,
      hubCalloutColor: calloutColor,
    );
  }

  Widget _buildHorizontalTopology(
    BuildContext context,
    QingyaPalette c,
    _LiveRoutingViewModel vm,
    List<_TargetNodeData> visibleTargets,
    int activeTargetCount,
    List<_TargetNodeData> dormantTargets,
    List<_TargetNodeData> foldedDormantTargets, {
    required bool canFoldDormant,
    required bool dormantFolded,
    required bool lockedStage,
    required double maxWidth,
    double? stageBoundedHeight,
  }) {
    final spacious = maxWidth >= 1360;
    final ultraSpacious = maxWidth >= 1800;
    final screenH = MediaQuery.sizeOf(context).height;
    final liveTeal = _routingOpticalTeal(c);

    final stageMinHeight = widget.availableHeight != null
        ? (widget.availableHeight! - 246.0).clamp(360.0, 1140.0)
        : (spacious
            ? ((screenH - 300.0).clamp(480.0, 1020.0))
            : 360.0);
    final stageHeightEstimate = lockedStage && stageBoundedHeight != null
        ? (stageBoundedHeight - 96.0).clamp(300.0, 1400.0)
        : stageMinHeight;

    final leftWidth = (maxWidth * 0.215).clamp(220.0, 424.0);
    final rightWidth = (maxWidth * 0.235).clamp(236.0, 456.0);

    final leftVisualCount = vm.clients.isEmpty ? 1 : vm.clients.length;
    final rightVisualCount = visibleTargets.isEmpty && !dormantFolded
        ? 1
        : visibleTargets.length + (dormantFolded ? 1 : 0);
    final leftDense = leftVisualCount > _denseThreshold ||
        (stageHeightEstimate < 540 && leftVisualCount >= 5);
    final rightDense = rightVisualCount > _denseThreshold ||
        (stageHeightEstimate < 540 && rightVisualCount >= 5);

    final leftCardGap =
        leftDense ? 7.0 : (ultraSpacious ? 14.0 : (spacious ? 12.0 : 9.0));
    final rightCardGap =
        rightDense ? 7.0 : (ultraSpacious ? 13.0 : (spacious ? 10.0 : 8.0));

    final spotlight = _resolveSpotlight(
      c,
      vm,
      visibleTargets,
      foldedDormantTargets,
    );

    final leftIds = [
      if (vm.clients.isEmpty) '_empty' else ...vm.clients.map((e) => e.id),
    ];
    final rightIds = [
      if (visibleTargets.isEmpty && !dormantFolded)
        '_empty'
      else ...[
        ...visibleTargets.map((e) => e.id),
        if (dormantFolded) _dormantGroupKey,
      ],
    ];
    final runningRightIds = <String>{
      for (final t in visibleTargets)
        if (t is _ServiceNodeData && t.isRunning)
          t.id
        else if (t is _ProjectGroupNodeData &&
            t.members.any((m) => m.isRunning))
          t.id,
    };
    final recentRightIds = <String>{
      for (final t in visibleTargets)
        if (t is _ServiceNodeData && t.lastCall != null)
          t.id
        else if (t is _ProjectGroupNodeData &&
            t.members.any((m) => m.lastCall != null))
          t.id,
    };
    final inFlightLeftIds = {
      for (final cl in vm.clients)
        if (cl.inFlight) cl.id,
      ...spotlight.liveLeft,
    };
    final inFlightRightIds = {...spotlight.liveRight};

    // 同步连续流光时钟（不触发重建）；若在途态切换则于本帧后安全启停 Ticker
    _clock.syncInFlightRoutes(inFlightLeftIds, inFlightRightIds);
    final nextHasInFlight =
        inFlightLeftIds.isNotEmpty || inFlightRightIds.isNotEmpty;
    if (nextHasInFlight != _hasActiveInFlight) {
      _hasActiveInFlight = nextHasInFlight;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncAnimationTicker();
      });
    }

    final effectivePulseTargetId = _activePulse == null
        ? null
        : _mapDisplayTargetId(
            _activePulse!.targetNodeId,
            visibleTargets,
            foldedDormantTargets,
          );

    // 构造左栏代理卡片
    final leftItems = <Widget>[];
    if (vm.clients.isEmpty) {
      leftItems.add(
        KeyedSubtree(
          key: _keyFor(_leftKeys, '_empty'),
          child: _EmptyClientNodeCard(
            configuredClients: vm.configuredClientCount,
            onJumpToClients: widget.onJumpToClients,
          ),
        ),
      );
    } else {
      for (var i = 0; i < vm.clients.length; i++) {
        if (i > 0) leftItems.add(SizedBox(height: leftCardGap));
        final client = vm.clients[i];
        leftItems.add(
          KeyedSubtree(
            key: _keyFor(_leftKeys, client.id),
            child: _ClientNodeCard(
              node: client,
              spacious: spacious,
              dense: leftDense,
              highlighted: spotlight.focusLeft.contains(client.id) ||
                  spotlight.liveLeft.contains(client.id),
              dimmed: spotlight.hasSpotlight &&
                  !spotlight.focusLeft.contains(client.id),
              accentColor: _activePulse != null &&
                      _activePulse!.clientNodeId == client.id
                  ? _pulseAccentFor(c)
                  : c.primary,
              onHoverChanged: (hover) {
                final next = hover ? client.id : null;
                if (_hoveredClientId != next) {
                  setState(() => _hoveredClientId = next);
                }
              },
              onTap: client.lastCall != null
                  ? () => _triggerPulse(client.lastCall!, vm)
                  : () => setState(() {
                        _hoveredClientId =
                            _hoveredClientId == client.id ? null : client.id;
                      }),
              onDoubleTap: () => _openClientAgentDetail(client),
              onOpenDetail: () => _openClientAgentDetail(client),
            ),
          ),
        );
      }
    }

    // 构造右栏上游服务 / 项目分组 / 休眠待命折叠分组
    final rightItems = <Widget>[];
    if (visibleTargets.isEmpty && !dormantFolded) {
      rightItems.add(
        KeyedSubtree(
          key: _keyFor(_rightKeys, '_empty'),
          child: _EmptyTargetNodeCard(
            canImport: isMcpDesktopEditMode(context) &&
                vm.machineOnline &&
                widget.onOpenImport != null,
            onOpenImport: widget.onOpenImport,
          ),
        ),
      );
    } else {
      for (var i = 0; i < visibleTargets.length; i++) {
        if (canFoldDormant && _showDormantTargets && i == activeTargetCount) {
          if (rightItems.isNotEmpty) {
            rightItems.add(SizedBox(height: rightCardGap + 3));
          }
          rightItems.add(
            _DormantTargetsToggleStrip(
              count: dormantTargets.length,
              onCollapse: () {
                qingyaHapticSelection();
                setState(() => _showDormantTargets = false);
                _scheduleMeasure();
              },
            ),
          );
          rightItems.add(SizedBox(height: rightCardGap));
        } else if (rightItems.isNotEmpty) {
          rightItems.add(SizedBox(height: rightCardGap));
        }
        final target = visibleTargets[i];
        rightItems.add(
          KeyedSubtree(
            key: _keyFor(_rightKeys, target.id),
            child: _buildTargetCard(
              target,
              c,
              spacious: spacious,
              dense: rightDense,
              highlighted: spotlight.focusRight.contains(target.id) ||
                  spotlight.liveRight.contains(target.id),
              dimmed: spotlight.hasSpotlight &&
                  !spotlight.focusRight.contains(target.id),
            ),
          ),
        );
      }
      if (dormantFolded) {
        if (rightItems.isNotEmpty) {
          rightItems.add(SizedBox(height: rightCardGap));
        }
        rightItems.add(
          KeyedSubtree(
            key: _keyFor(_rightKeys, _dormantGroupKey),
            child: _DormantTargetsGroupCard(
              count: dormantTargets.length,
              dense: rightDense,
              highlighted: spotlight.focusRight.contains(_dormantGroupKey),
              dimmed: spotlight.hasSpotlight &&
                  !spotlight.focusRight.contains(_dormantGroupKey),
              onHoverChanged: (hover) {
                final next = hover ? _dormantGroupKey : null;
                if (_hoveredTargetId != next) {
                  setState(() => _hoveredTargetId = next);
                }
              },
              onTap: () {
                qingyaHapticSelection();
                setState(() => _showDormantTargets = true);
                _scheduleMeasure();
              },
            ),
          ),
        );
      }
    }

    final leftLane = _buildSideLane(
      viewportKey: _leftViewportKey,
      scrollViewKey: _leftScrollViewKey,
      controller: _leftScrollCtrl,
      fadeNotifier: _leftFadeNotifier,
      lockedStage: lockedStage,
      header: _AxisLaneHeader(
        label: '已接入代理',
        count: vm.clients.length,
        spacious: spacious,
        accentColor:
            vm.clients.isNotEmpty && vm.gatewayRunning && vm.machineOnline
                ? liveTeal
                : c.textTertiary,
      ),
      headerGap: leftDense ? 8 : (spacious ? 12 : 10),
      items: leftItems,
    );

    final rightLane = _buildSideLane(
      viewportKey: _rightViewportKey,
      scrollViewKey: _rightScrollViewKey,
      controller: _rightScrollCtrl,
      fadeNotifier: _rightFadeNotifier,
      lockedStage: lockedStage,
      header: _AxisLaneHeader(
        label: '上游路由',
        count: vm.targets.length,
        alignEnd: true,
        spacious: spacious,
        accentColor: runningRightIds.isNotEmpty ? liveTeal : c.textTertiary,
      ),
      headerGap: rightDense ? 8 : (spacious ? 12 : 10),
      items: rightItems,
    );

    final centerHub = Center(
      child: _GatewayHubNode(
        emblemKey: _hubKey,
        clock: _clock,
        endpointPath: vm.endpointPath,
        gatewayRunning: vm.gatewayRunning && vm.machineOnline,
        gatewayStateLabel: !vm.machineOnline
            ? '离线'
            : (vm.gatewayRunning
                ? ''
                : mcpGatewayStateLabel(vm.gatewayState)),
        pulsing: _activePulse != null || vm.liveInFlight.isNotEmpty,
        pulseColor: _activePulse != null ? _pulseAccentFor(c) : c.primary,
        calloutTool: spotlight.hubCalloutTool,
        calloutMeta: spotlight.hubCalloutMeta,
        calloutColor: spotlight.hubCalloutColor,
        spacious: spacious,
        ultraSpacious: ultraSpacious,
        routeSummary: spacious && vm.gatewayRunning && vm.machineOnline
            ? '${vm.clients.length} 代理 · ${vm.targets.length} 路由'
            : null,
      ),
    );

    final contentRow = Padding(
      padding: EdgeInsets.symmetric(
        horizontal: spacious ? 6 : 2,
        vertical: lockedStage
            ? (ultraSpacious ? 16 : 12)
            : (ultraSpacious ? 26 : (spacious ? 20 : 14)),
      ),
      child: Row(
        crossAxisAlignment: lockedStage
            ? CrossAxisAlignment.stretch
            : CrossAxisAlignment.center,
        children: [
          SizedBox(width: leftWidth, child: leftLane),
          Expanded(child: centerHub),
          SizedBox(width: rightWidth, child: rightLane),
        ],
      ),
    );

    return NotificationListener<SizeChangedLayoutNotification>(
      onNotification: (_) {
        _scheduleMeasure();
        return false;
      },
      child: SizeChangedLayoutNotifier(
        child: Stack(
          key: _canvasKey,
          clipBehavior: Clip.none,
          children: [
            // 1. 静态背景层：全幅渐隐坐标点阵 + 十字光学基准轴 + 四层精密轨道环（离屏缓存，动画/滚动零重绘）
            Positioned.fill(
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: _RoutingBackdropPainter(
                    palette: c,
                    geometry: _geometry,
                    gatewayRunning: vm.gatewayRunning && vm.machineOnline,
                    spacious: spacious,
                    ultraSpacious: ultraSpacious,
                  ),
                ),
              ),
            ),

            // 2. 动态连线与呼吸光环层：弧面分布落点 + 滚动零延迟跟随 + 在途连续流光 + 单次回放彗尾
            Positioned.fill(
              child: IgnorePointer(
                child: RepaintBoundary(
                  child: CustomPaint(
                    painter: _TopologyCurvesPainter(
                      repaint: _dynamicRepaintListenable,
                      clock: _clock,
                      palette: c,
                      geometry: _geometry,
                      curveCache: _curveCache,
                      leftScrollCtrl: _leftScrollCtrl,
                      rightScrollCtrl: _rightScrollCtrl,
                      leftFadeNotifier: _leftFadeNotifier,
                      rightFadeNotifier: _rightFadeNotifier,
                      leftIds: leftIds,
                      rightIds: rightIds,
                      runningRightIds: runningRightIds,
                      recentRightIds: recentRightIds,
                      inFlightLeftIds: inFlightLeftIds,
                      inFlightRightIds: inFlightRightIds,
                      leftWidth: leftWidth,
                      rightWidth: rightWidth,
                      focusLeftIds: spotlight.focusLeft,
                      focusRightIds: spotlight.focusRight,
                      hasSpotlight: spotlight.hasSpotlight,
                      activePulse: _activePulse,
                      effectivePulseTargetId: effectivePulseTargetId,
                      gatewayRunning: vm.gatewayRunning && vm.machineOnline,
                      hasLiveClients: vm.clients.isNotEmpty,
                      hasTargets: visibleTargets.isNotEmpty || dormantFolded,
                      spacious: spacious,
                      ultraSpacious: ultraSpacious,
                    ),
                  ),
                ),
              ),
            ),

            // 3. 内容层：三栏开放式主内容（一屏锁定时中枢居中不动，左右两栏独立轻滚）
            if (lockedStage)
              Positioned.fill(child: contentRow)
            else
              ConstrainedBox(
                constraints: BoxConstraints(minHeight: stageMinHeight),
                child: contentRow,
              ),

            // 4. 前景端口层：圆形枢纽弧面汇流轨道与分布式微插座 + 随滚动零延迟贴合的卡片边缘端口
            Positioned.fill(
              child: IgnorePointer(
                child: RepaintBoundary(
                  child: CustomPaint(
                    painter: _TopologyPortsPainter(
                      repaint: _dynamicRepaintListenable,
                      clock: _clock,
                      palette: c,
                      geometry: _geometry,
                      curveCache: _curveCache,
                      leftScrollCtrl: _leftScrollCtrl,
                      rightScrollCtrl: _rightScrollCtrl,
                      leftFadeNotifier: _leftFadeNotifier,
                      rightFadeNotifier: _rightFadeNotifier,
                      leftIds: leftIds,
                      rightIds: rightIds,
                      leftWidth: leftWidth,
                      rightWidth: rightWidth,
                      runningRightIds: runningRightIds,
                      recentRightIds: recentRightIds,
                      gatewayRunning: vm.gatewayRunning && vm.machineOnline,
                      hasLiveClients: vm.clients.isNotEmpty &&
                          vm.gatewayRunning &&
                          vm.machineOnline,
                      inFlightLeftIds: inFlightLeftIds,
                      inFlightRightIds: inFlightRightIds,
                      focusLeftIds: spotlight.focusLeft,
                      focusRightIds: spotlight.focusRight,
                      hasSpotlight: spotlight.hasSpotlight,
                      activePulse: _activePulse,
                      effectivePulseTargetId: effectivePulseTargetId,
                      spacious: spacious,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 窄屏（手机端）开放式纵向拓扑流，无外框包裹，确保 360px 零溢出。
  Widget _buildVerticalTopology(
    BuildContext context,
    QingyaPalette c,
    _LiveRoutingViewModel vm,
    List<_TargetNodeData> visibleTargets,
    int activeTargetCount,
    List<_TargetNodeData> dormantTargets, {
    required bool canFoldDormant,
    required bool dormantFolded,
  }) {
    final liveTeal = _routingOpticalTeal(c);
    final hasLive = vm.liveInFlight.isNotEmpty;
    final activeColor = _activePulse != null
        ? _pulseAccentFor(c)
        : (hasLive ? c.primary : liveTeal);
    final liveLeftIds = {
      for (final ev in vm.liveInFlight)
        if (_matchClientIdForLiveEvent(ev, vm.clients) != null)
          _matchClientIdForLiveEvent(ev, vm.clients)!,
    };
    final liveRightIds = {
      for (final ev in vm.liveInFlight)
        if (_matchTargetIdForLiveEvent(ev, visibleTargets) != null)
          _matchTargetIdForLiveEvent(ev, visibleTargets)!,
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _AxisLaneHeader(
            label: '已接入代理',
            count: vm.clients.length,
            accentColor: vm.clients.isNotEmpty &&
                    vm.gatewayRunning &&
                    vm.machineOnline
                ? liveTeal
                : c.textTertiary,
          ),
          const SizedBox(height: 10),
          if (vm.clients.isEmpty)
            _EmptyClientNodeCard(
              configuredClients: vm.configuredClientCount,
              onJumpToClients: widget.onJumpToClients,
            )
          else
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < vm.clients.length; i++) ...[
                  if (i > 0) const SizedBox(height: 8),
                  _ClientNodeCard(
                    node: vm.clients[i],
                    highlighted:
                        _activePulse?.clientNodeId == vm.clients[i].id ||
                            liveLeftIds.contains(vm.clients[i].id),
                    dimmed: false,
                    accentColor: activeColor,
                    onTap: vm.clients[i].lastCall != null
                        ? () => _triggerPulse(vm.clients[i].lastCall!, vm)
                        : () => _openClientAgentDetail(vm.clients[i]),
                    onDoubleTap: () => _openClientAgentDetail(vm.clients[i]),
                    onOpenDetail: () => _openClientAgentDetail(vm.clients[i]),
                  ),
                ],
              ],
            ),
          _verticalSignalSpine(
            c,
            active: _activePulse != null || hasLive,
            color: activeColor,
          ),
          Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 9),
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(QingyaRadius.pill),
                border: Border.all(
                  color: (_activePulse != null || hasLive)
                      ? activeColor.withValues(alpha: 0.7)
                      : c.hairline.withValues(alpha: 0.7),
                ),
                boxShadow: c.selectedShadow,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  QingyaBrandMark(
                    size: 24,
                    monochrome: !(vm.gatewayRunning && vm.machineOnline),
                  ),
                  const SizedBox(width: 9),
                  Text(
                    '轻芽网关',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: c.textPrimary,
                    ),
                  ),
                  const SizedBox(width: 7),
                  Text(
                    vm.endpointPath,
                    style: qingyaMonoStyle(
                      size: 11,
                      color: c.textTertiary,
                      tabular: false,
                    ),
                  ),
                ],
              ),
            ),
          ),
          _verticalSignalSpine(
            c,
            active: _activePulse != null || hasLive,
            color: activeColor,
          ),
          _AxisLaneHeader(
            label: '上游路由',
            count: vm.targets.length,
            accentColor: vm.targets.any(_isActiveTarget)
                ? liveTeal
                : c.textTertiary,
          ),
          const SizedBox(height: 10),
          if (visibleTargets.isEmpty && !dormantFolded)
            _EmptyTargetNodeCard(
              canImport: isMcpDesktopEditMode(context) &&
                  vm.machineOnline &&
                  widget.onOpenImport != null,
              onOpenImport: widget.onOpenImport,
            )
          else
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < visibleTargets.length; i++) ...[
                  if (canFoldDormant &&
                      _showDormantTargets &&
                      i == activeTargetCount) ...[
                    if (i > 0) const SizedBox(height: 10),
                    _DormantTargetsToggleStrip(
                      count: dormantTargets.length,
                      onCollapse: () =>
                          setState(() => _showDormantTargets = false),
                    ),
                    const SizedBox(height: 8),
                  ] else if (i > 0)
                    const SizedBox(height: 8),
                  _buildTargetCard(
                    visibleTargets[i],
                    c,
                    highlighted:
                        _activePulse?.targetNodeId == visibleTargets[i].id ||
                            liveRightIds.contains(visibleTargets[i].id),
                    dimmed: false,
                  ),
                ],
                if (dormantFolded) ...[
                  if (visibleTargets.isNotEmpty) const SizedBox(height: 8),
                  _DormantTargetsGroupCard(
                    count: dormantTargets.length,
                    dense: false,
                    highlighted: false,
                    dimmed: false,
                    onTap: () => setState(() => _showDormantTargets = true),
                  ),
                ],
              ],
            ),
        ],
      ),
    );
  }

  Widget _verticalSignalSpine(
    QingyaPalette c, {
    required bool active,
    Color? color,
  }) {
    final col = active ? (color ?? _pulseAccentFor(c)) : c.border;
    return SizedBox(
      height: 26,
      child: Center(
        child: Container(
          width: active ? 2 : 1.2,
          height: 26,
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                col.withValues(alpha: active ? 0.35 : 0.18),
                col.withValues(alpha: active ? 0.90 : 0.62),
                col.withValues(alpha: active ? 0.35 : 0.18),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTargetCard(
    _TargetNodeData target,
    QingyaPalette c, {
    required bool highlighted,
    required bool dimmed,
    bool spacious = false,
    bool dense = false,
  }) {
    final accentColor = _activePulse != null ? _pulseAccentFor(c) : c.primary;
    if (target is _ProjectGroupNodeData) {
      final expanded = _expandedProjects.contains(target.projectId);
      return _ProjectGroupNodeCard(
        node: target,
        expanded: expanded,
        spacious: spacious,
        dense: dense,
        highlighted: highlighted,
        dimmed: dimmed,
        accentColor: accentColor,
        onToggleExpand: () {
          setState(() {
            if (expanded) {
              _expandedProjects.remove(target.projectId);
            } else {
              _expandedProjects.add(target.projectId);
            }
          });
          _scheduleMeasure();
        },
        onHoverChanged: (hover) {
          final next = hover ? target.id : null;
          if (_hoveredTargetId != next) {
            setState(() => _hoveredTargetId = next);
          }
        },
        onTapMember: _openServiceDetail,
      );
    }
    final service = target as _ServiceNodeData;
    return _ServiceNodeCard(
      node: service,
      spacious: spacious,
      dense: dense,
      highlighted: highlighted,
      dimmed: dimmed,
      accentColor: accentColor,
      onHoverChanged: (hover) {
        final next = hover ? service.id : null;
        if (_hoveredTargetId != next) {
          setState(() => _hoveredTargetId = next);
        }
      },
      onTap: () => _openServiceDetail(service),
    );
  }

  /// 底部开放式实时轨迹条：主焦点调用详情直达 + 可点击切换回放最近调用 + 查看日志入口。
  Widget _buildSignalStrip(
    BuildContext context,
    QingyaPalette c,
    _LiveRoutingViewModel vm,
    MCPCallSummary? call,
  ) {
    final activeLive =
        _activePulse == null && vm.liveInFlight.isNotEmpty
            ? vm.liveInFlight.first
            : null;
    final Widget primaryTrace;
    if (activeLive != null) {
      final ident = _resolveAgentIdentity(
        clientKind: activeLive.clientKind,
        clientName: activeLive.clientName,
      );
      final clientLabel = ident.title;
      final slug = ident.slug;
      primaryTrace = Padding(
        padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
        child: Row(
          children: [
            AgentIcon(
              agent: slug,
              size: 13,
              framed: true,
              frameSize: 22,
              borderRadius: 6,
            ),
            const SizedBox(width: 8),
            _SignalStatusDot(color: c.primary, glowing: true, size: 7),
            const SizedBox(width: 8),
            Expanded(
              child: Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: clientLabel,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                    TextSpan(
                      text: '  ›  ',
                      style: TextStyle(fontSize: 12, color: c.textTertiary),
                    ),
                    TextSpan(
                      text: activeLive.toolName,
                      style: qingyaMonoStyle(
                        size: 12,
                        weight: FontWeight.w600,
                        color: c.primary,
                        tabular: false,
                      ),
                    ),
                  ],
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: 10),
            Text(
              vm.liveInFlight.length > 1
                  ? '执行中 (${vm.liveInFlight.length})'
                  : '执行中',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: c.primary,
              ),
            ),
          ],
        ),
      );
    } else if (call == null) {
      primaryTrace = Row(
        children: [
          Icon(Icons.route_rounded, size: 15, color: c.textTertiary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '客户端通过网关调用工具后，路由轨迹会实时流经此处',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12.5, color: c.textTertiary),
            ),
          ),
        ],
      );
    } else {
      final isOk = call.status == kMCPCallStatusOK;
      final isBlocked = call.status == kMCPCallStatusBlocked;
      final statusColor =
          isOk ? c.done : (isBlocked ? c.working : c.confirm);
      final statusGlyph = isOk ? '✓' : (isBlocked ? '⊘' : '✕');
      final ident = _resolveAgentIdentity(
        clientKind: call.clientKind,
        clientName: call.clientName,
      );
      final clientLabel = ident.title;
      final slug = ident.slug;
      final narrowBar = MediaQuery.sizeOf(context).width < 520;
      final exactTime = call.occurredAt != null
          ? (narrowBar
              ? formatClockTimeWithSeconds(call.occurredAt)
              : formatDateTimeCompact(call.occurredAt))
          : '';

      primaryTrace = InkWell(
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        onTap: () => unawaited(
          showMcpCallDetailSheet(context, ref, summary: call),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
          child: Row(
            children: [
              AgentIcon(
                agent: slug,
                size: 13,
                framed: true,
                frameSize: 22,
                borderRadius: 6,
              ),
              const SizedBox(width: 8),
              Container(
                width: 18,
                height: 18,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: statusColor.withValues(alpha: c.isDark ? 0.18 : 0.12),
                  shape: BoxShape.circle,
                ),
                child: Text(
                  statusGlyph,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: statusColor,
                    height: 1.0,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: clientLabel,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                      TextSpan(
                        text: '  ›  ',
                        style: TextStyle(
                          fontSize: 12,
                          color: c.textTertiary,
                        ),
                      ),
                      TextSpan(
                        text: call.toolName,
                        style: qingyaMonoStyle(
                          size: 12,
                          color: c.textSecondary,
                          tabular: false,
                        ),
                      ),
                      if (call.durationMs > 0)
                        TextSpan(
                          text: '  (${formatDurationMs(call.durationMs)})',
                          style: qingyaMonoStyle(
                            size: 11.5,
                            color: c.textTertiary,
                          ),
                        ),
                    ],
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (exactTime.isNotEmpty) ...[
                const SizedBox(width: 10),
                Text(
                  exactTime,
                  style: qingyaMonoStyle(
                    size: 11.5,
                    color: c.textTertiary,
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }

    return Row(
      children: [
        Expanded(child: primaryTrace),
        const SizedBox(width: 12),
        InkWell(
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
          onTap: widget.onJumpToCalls,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '查看日志',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.textSecondary,
                  ),
                ),
                const SizedBox(width: 2),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 15,
                  color: c.textTertiary,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Color _pulseAccentFor(QingyaPalette c) {
    final p = _activePulse;
    if (p == null) return _routingOpticalTeal(c);
    if (p.isError) return c.confirm;
    if (p.isBlocked) return c.working;
    return _routingOpticalTeal(c);
  }
}

// =============================================================================
// 无边框结构元素：渐隐细线 / 列标 / 操作胶囊 / 最近轨迹胶囊 / 遥测指标带
// =============================================================================

class _FadingHairline extends StatelessWidget {
  const _FadingHairline({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 1,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [
            color.withValues(alpha: 0.0),
            color.withValues(alpha: 0.85),
            color.withValues(alpha: 0.85),
            color.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.12, 0.88, 1.0],
        ),
      ),
    );
  }
}

class _AxisLaneHeader extends StatelessWidget {
  const _AxisLaneHeader({
    required this.label,
    required this.count,
    this.alignEnd = false,
    this.spacious = false,
    this.accentColor,
  });

  final String label;
  final int count;
  final bool alignEnd;
  final bool spacious;
  final Color? accentColor;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final dotColor = accentColor ?? c.textTertiary;
    final labelGroup = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!alignEnd) ...[
          Container(
            width: 5,
            height: 5,
            decoration: BoxDecoration(
              color: dotColor.withValues(alpha: 0.78),
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 7),
        ],
        Text(
          label,
          style: TextStyle(
            fontSize: spacious ? 12 : 11.5,
            fontWeight: FontWeight.w600,
            color: c.textTertiary,
            letterSpacing: 0.2,
          ),
        ),
        const SizedBox(width: 6),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
          decoration: BoxDecoration(
            color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.72 : 0.85),
            borderRadius: BorderRadius.circular(QingyaRadius.pill),
          ),
          child: Text(
            '$count',
            style: qingyaMonoStyle(
              size: 10.5,
              weight: FontWeight.w600,
              color: c.textSecondary,
            ),
          ),
        ),
        if (alignEnd) ...[
          const SizedBox(width: 7),
          Container(
            width: 5,
            height: 5,
            decoration: BoxDecoration(
              color: dotColor.withValues(alpha: 0.78),
              shape: BoxShape.circle,
            ),
          ),
        ],
      ],
    );

    if (!spacious) {
      return Row(
        mainAxisAlignment:
            alignEnd ? MainAxisAlignment.end : MainAxisAlignment.start,
        children: [labelGroup],
      );
    }

    final rule = Expanded(
      child: Container(
        height: 1,
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: alignEnd
                ? [
                    c.divider.withValues(alpha: 0.0),
                    c.divider.withValues(alpha: 0.72),
                  ]
                : [
                    c.divider.withValues(alpha: 0.72),
                    c.divider.withValues(alpha: 0.0),
                  ],
          ),
        ),
      ),
    );

    return Row(
      children: alignEnd
          ? [rule, const SizedBox(width: 10), labelGroup]
          : [labelGroup, const SizedBox(width: 10), rule],
    );
  }
}

class _SignalStatusDot extends StatelessWidget {
  const _SignalStatusDot({
    required this.color,
    required this.glowing,
    this.size = 7,
  });

  final Color color;
  final bool glowing;
  final double size;

  @override
  Widget build(BuildContext context) {
    if (!glowing) {
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      );
    }
    return QingyaBreathingDot(
      color: color,
      size: size,
      breathing: true,
    );
  }
}

class _OpenActionPill extends StatelessWidget {
  const _OpenActionPill({
    required this.label,
    required this.icon,
    required this.enabled,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return AnimatedOpacity(
      duration: const Duration(milliseconds: 140),
      opacity: enabled ? 1.0 : 0.42,
      child: Material(
        color: c.isDark
            ? c.card.withValues(alpha: 0.85)
            : c.card.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
        child: InkWell(
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
          onTap: enabled ? onTap : null,
          child: Container(
            height: 31,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(QingyaRadius.pill),
              boxShadow: c.isDark
                  ? null
                  : const [
                      BoxShadow(
                        color: Color(0x0A0E0E0F),
                        blurRadius: 6,
                        offset: Offset(0, 1),
                      ),
                    ],
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 15, color: c.textPrimary),
                const SizedBox(width: 5),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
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

/// 底部无边框建筑感遥测指标带：聚合全部在线设备状态，直接落在页面底色上，仅以极细发丝分隔。
class _BorderlessTelemetryLedger extends StatelessWidget {
  const _BorderlessTelemetryLedger({
    required this.state,
    required this.machines,
    required this.serviceCount,
    required this.onTapServices,
  });

  final McpGatewayState state;
  final List<MCPMachineOverviewItem> machines;
  final int serviceCount;
  final VoidCallback onTapServices;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final onlineCount = machines.where((m) => m.online).length;
    var runningGateways = 0;
    var hasConflict = false;
    var runningUp = 0;
    var sleepingUp = 0;
    var exposedTools = 0;
    var estimatedTokens = 0;
    var totalMemoryBytes = 0;
    var totalConnections = 0;
    final activeAgents = <String>{};

    for (final m in machines) {
      final d = state.detailFor(m.machineId);
      final sum = d?.summary ?? m.summary;
      if (m.online && sum.isRunning) runningGateways++;
      if (m.online && sum.hasPortConflict) hasConflict = true;
      runningUp += sum.runningUpstreams;
      sleepingUp += sum.sleepingUpstreams;
      exposedTools += sum.exposedTools;
      estimatedTokens += sum.estimatedTokens;
      totalMemoryBytes += sum.totalMemoryBytes;
      totalConnections += sum.activeSessions;
      for (final s in d?.activeSessions ?? const <MCPActiveSession>[]) {
        activeAgents.add(
          _resolveAgentIdentity(
            clientKind: s.clientKind,
            clientName: s.clientName,
          ).key,
        );
      }
    }

    final singleMachine = machines.length == 1 ? machines.first : null;
    final singleSummary = singleMachine == null
        ? null
        : (state.detailFor(singleMachine.machineId)?.summary ??
            singleMachine.summary);

    final Color stateColor;
    final String stateText;
    final String stateSub;
    if (singleMachine != null && singleSummary != null) {
      stateColor = !singleMachine.online
          ? c.offline
          : (singleSummary.isRunning
              ? c.done
              : (singleSummary.hasPortConflict ? c.confirm : c.working));
      stateText = !singleMachine.online
          ? '离线'
          : mcpGatewayStateLabel(singleSummary.state);
      stateSub = singleSummary.listenAddr.isNotEmpty
          ? singleSummary.listenAddr
          : '配置 v${singleSummary.configVersion}';
    } else {
      stateColor = onlineCount == 0
          ? c.offline
          : (runningGateways > 0
              ? c.done
              : (hasConflict ? c.confirm : c.working));
      stateText = onlineCount == 0
          ? '全部离线'
          : (runningGateways > 0 ? '$runningGateways/${machines.length} 运行中' : '未运行');
      stateSub = '$onlineCount/${machines.length} 台设备在线';
    }

    final agentSubtext = activeAgents.isNotEmpty
        ? '${activeAgents.length} 个代理 · $totalConnections 条连接'
        : (totalConnections > 0 ? '$totalConnections 条活跃连接' : '当前空闲');

    final cells = <_TelemetryCellData>[
      _TelemetryCellData(
        label: '网关状态',
        value: stateText,
        accent: stateColor,
        subtext: stateSub,
      ),
      _TelemetryCellData(
        label: '工具服务',
        value: '$serviceCount',
        subtext: '$runningUp 运行 · $sleepingUp 休眠',
        ratio: serviceCount > 0 ? (runningUp / serviceCount).clamp(0.0, 1.0) : null,
        accent: runningUp > 0 ? c.done : null,
        onTap: onTapServices,
      ),
      _TelemetryCellData(
        label: '暴露工具',
        value: '$exposedTools',
        subtext: estimatedTokens > 0
            ? '约 ~${formatTokens(estimatedTokens)} 词元'
            : '暂无工具目录',
      ),
      _TelemetryCellData(
        label: '进程内存',
        value: totalMemoryBytes > 0
            ? formatMemoryBytes(totalMemoryBytes)
            : '0 B',
        subtext: agentSubtext,
      ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _FadingHairline(color: c.divider),
        LayoutBuilder(
          builder: (context, constraints) {
            final horizontal = constraints.maxWidth >= 560;
            final ultraWide = constraints.maxWidth >= 1440;
            if (horizontal) {
              return IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < cells.length; i++) ...[
                      if (i > 0)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 16),
                          child: Container(
                            width: 1,
                            color: c.divider.withValues(alpha: 0.72),
                          ),
                        ),
                      Expanded(
                        child: _buildCell(
                          c,
                          cells[i],
                          firstInRow: i == 0,
                          spacious: constraints.maxWidth >= 760,
                          ultraWide: ultraWide,
                        ),
                      ),
                    ],
                  ],
                ),
              );
            }

            // 手机端 2x2 无边框紧凑指标格
            return Column(
              children: [
                IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: _buildCell(
                          c,
                          cells[0],
                          firstInRow: true,
                          spacious: false,
                          ultraWide: false,
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        child: Container(width: 1, color: c.divider),
                      ),
                      Expanded(
                        child: _buildCell(
                          c,
                          cells[1],
                          firstInRow: false,
                          spacious: false,
                          ultraWide: false,
                        ),
                      ),
                    ],
                  ),
                ),
                const QingyaDashedDivider(),
                IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: _buildCell(
                          c,
                          cells[2],
                          firstInRow: true,
                          spacious: false,
                          ultraWide: false,
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        child: Container(width: 1, color: c.divider),
                      ),
                      Expanded(
                        child: _buildCell(
                          c,
                          cells[3],
                          firstInRow: false,
                          spacious: false,
                          ultraWide: false,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ],
    );
  }

  Widget _buildCell(
    QingyaPalette c,
    _TelemetryCellData data, {
    required bool firstInRow,
    required bool spacious,
    required bool ultraWide,
  }) {
    final content = Padding(
      padding: EdgeInsets.fromLTRB(
        firstInRow ? (spacious ? 4 : 2) : (ultraWide ? 28 : (spacious ? 22 : 12)),
        spacious ? 14 : 12,
        spacious ? 20 : 10,
        spacious ? 10 : 10,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              if (data.accent != null) ...[
                if (data.label == '网关状态' && data.accent == c.done)
                  QingyaBreathingDot(
                    color: data.accent!,
                    size: 6,
                    breathing: true,
                  )
                else
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: data.accent,
                      shape: BoxShape.circle,
                    ),
                  ),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: Text(
                  data.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: c.textTertiary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 7),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              data.value,
              maxLines: 1,
              style: TextStyle(
                fontSize: ultraWide ? 26 : (spacious ? 23 : 20),
                fontWeight: FontWeight.w700,
                color: c.textPrimary,
                height: 1.08,
                letterSpacing: -0.6,
                fontFeatures: kTabularFigures,
              ),
            ),
          ),
          const SizedBox(height: 5),
          Text(
            data.subtext,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              color: c.textTertiary,
              fontFeatures: kTabularFigures,
            ),
          ),
          if (data.ratio != null) ...[
            const SizedBox(height: 7),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 168),
              child: Container(
                height: 3.5,
                decoration: BoxDecoration(
                  color: c.surfaceSubtle,
                  borderRadius: BorderRadius.circular(QingyaRadius.pill),
                ),
                alignment: Alignment.centerLeft,
                child: data.ratio! <= 0
                    ? null
                    : FractionallySizedBox(
                        widthFactor: data.ratio!.clamp(0.05, 1.0),
                        child: Container(
                          height: 3.5,
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              colors: [
                                c.done.withValues(alpha: 0.70),
                                c.done,
                              ],
                            ),
                            borderRadius:
                                BorderRadius.circular(QingyaRadius.pill),
                          ),
                        ),
                      ),
              ),
            ),
          ],
        ],
      ),
    );

    if (data.onTap == null) return content;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        hoverColor: c.surfaceSubtle.withValues(alpha: 0.45),
        onTap: data.onTap,
        child: content,
      ),
    );
  }
}

class _TelemetryCellData {
  const _TelemetryCellData({
    required this.label,
    required this.value,
    required this.subtext,
    this.accent,
    this.ratio,
    this.onTap,
  });

  final String label;
  final String value;
  final String subtext;
  final Color? accent;
  final double? ratio;
  final VoidCallback? onTap;
}

// =============================================================================
// 悬浮轻盈节点：左客户端会话 / 中轻芽网关枢纽 / 右独立服务 / 右项目分组
// =============================================================================

class _ClientNodeCard extends StatelessWidget {
  const _ClientNodeCard({
    required this.node,
    required this.highlighted,
    required this.dimmed,
    required this.accentColor,
    this.spacious = false,
    this.dense = false,
    this.onHoverChanged,
    this.onTap,
    this.onDoubleTap,
    this.onOpenDetail,
  });

  final _ClientNodeData node;
  final bool highlighted;
  final bool dimmed;
  final Color accentColor;
  final bool spacious;
  final bool dense;
  final ValueChanged<bool>? onHoverChanged;
  final VoidCallback? onTap;
  final VoidCallback? onDoubleTap;
  final VoidCallback? onOpenDetail;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final liveTeal = _routingOpticalTeal(c);
    final statusColor = node.inFlight ? c.primary : liveTeal;
    final statusLabel = node.inFlight ? '调用中' : '已连接';
    final projColor = node.projectColor ?? liveTeal;
    final edgeColor = node.inFlight
        ? c.primary
        : (node.pendingSync ? c.working : liveTeal);
    final lastTool = node.liveCall != null
        ? _compactToolName(node.liveCall!.toolName, node.liveCall!.upstreamId)
        : (node.lastCall != null
            ? _compactToolName(
                node.lastCall!.toolName,
                node.lastCall!.upstreamId,
              )
            : '');
    final isLiveExecuting = node.liveCall != null;
    final metaText = isLiveExecuting
        ? '执行中'
        : (node.latencyMs != null && node.latencyMs! > 0
            ? formatDurationMs(node.latencyMs!)
            : '${node.toolCount} 工具');

    return MouseRegion(
      onEnter: (_) => onHoverChanged?.call(true),
      onExit: (_) => onHoverChanged?.call(false),
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 180),
        opacity: dimmed ? 0.40 : 1.0,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          decoration: BoxDecoration(
            color: highlighted
                ? (c.isDark ? c.cardElevated : c.card)
                : c.card.withValues(alpha: c.isDark ? 0.92 : 0.98),
            borderRadius: BorderRadius.circular(QingyaRadius.md),
            border: Border.all(
              color: highlighted
                  ? accentColor.withValues(alpha: c.isDark ? 0.65 : 0.55)
                  : c.hairline.withValues(alpha: c.isDark ? 0.55 : 0.50),
              width: highlighted ? 1.15 : 0.75,
            ),
            boxShadow: highlighted
                ? [
                    ...c.selectedShadow,
                    BoxShadow(
                      color:
                          accentColor.withValues(alpha: c.isDark ? 0.22 : 0.12),
                      blurRadius: 16,
                      spreadRadius: -3,
                    ),
                  ]
                : c.cardShadow,
          ),
          clipBehavior: Clip.antiAlias,
          child: Stack(
            children: [
              Material(
                color: Colors.transparent,
                child: InkWell(
                  onTap: onTap,
                  onDoubleTap: onDoubleTap,
                  child: Stack(
                    children: [
                      // 深色模式下极淡顶部受光边
                      if (c.isDark)
                        Positioned(
                          left: 0,
                          right: 0,
                          top: 0,
                          child: Container(height: 1, color: c.topHighlight),
                        ),
                      // 左侧极细状态色条
                      Positioned(
                        left: 0,
                        top: dense ? 9 : 12,
                        bottom: dense ? 9 : 12,
                        child: Container(
                          width: 2.5,
                          decoration: BoxDecoration(
                            color: edgeColor.withValues(
                              alpha: highlighted ? 0.95 : 0.55,
                            ),
                            borderRadius: const BorderRadius.horizontal(
                              right: Radius.circular(2),
                            ),
                          ),
                        ),
                      ),
                      if (dense)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 8.5, 11, 8.5),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Row(
                                children: [
                                  AgentIcon(
                                    agent: node.agentSlug,
                                    size: 14.5,
                                    framed: true,
                                    frameSize: 24,
                                    borderRadius: 6.5,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      node.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12.6,
                                        fontWeight: FontWeight.w700,
                                        color: c.textPrimary,
                                        letterSpacing: -0.15,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 5),
                                  _SignalStatusDot(
                                    color: statusColor,
                                    glowing: node.inFlight,
                                    size: 5.5,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    statusLabel,
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w600,
                                      color: statusColor,
                                    ),
                                  ),
                                  if (onOpenDetail != null)
                                    const SizedBox(width: 20),
                                ],
                              ),
                              const SizedBox(height: 5),
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      lastTool.isNotEmpty
                                          ? lastTool
                                          : (node.projectName.isNotEmpty
                                              ? node.projectName
                                              : (node.sessionCount > 1
                                                  ? '${node.sessionCount} 连接'
                                                  : '全局路由')),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: qingyaMonoStyle(
                                        size: 10.5,
                                        color: highlighted
                                            ? accentColor
                                            : c.textTertiary,
                                        tabular: false,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  if (node.pendingSync) ...[
                                    Text(
                                      '待更新 · ',
                                      style: TextStyle(
                                        fontSize: 10.2,
                                        fontWeight: FontWeight.w600,
                                        color: c.working,
                                      ),
                                    ),
                                  ],
                                  Text(
                                    metaText,
                                    style: qingyaMonoStyle(
                                      size: 10.5,
                                      weight: isLiveExecuting
                                          ? FontWeight.w600
                                          : FontWeight.w500,
                                      color: isLiveExecuting
                                          ? c.primary
                                          : c.textTertiary,
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        )
                      else
                        Padding(
                          padding: spacious
                              ? const EdgeInsets.fromLTRB(16, 13.5, 14, 12.5)
                              : const EdgeInsets.fromLTRB(13, 11, 12, 10),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  AgentIcon(
                                    agent: node.agentSlug,
                                    size: spacious ? 19 : 17,
                                    framed: true,
                                    frameSize: spacious ? 34 : 29,
                                    borderRadius: spacious ? 9 : 8,
                                  ),
                                  SizedBox(width: spacious ? 11 : 9),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            Expanded(
                                              child: Text(
                                                node.title,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize:
                                                      spacious ? 14 : 13.2,
                                                  fontWeight: FontWeight.w700,
                                                  color: c.textPrimary,
                                                  letterSpacing: -0.15,
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 6),
                                            _SignalStatusDot(
                                              color: statusColor,
                                              glowing: node.inFlight,
                                              size: 6,
                                            ),
                                            const SizedBox(width: 4),
                                            Text(
                                              statusLabel,
                                              style: TextStyle(
                                                fontSize: 11,
                                                fontWeight: FontWeight.w600,
                                                color: statusColor,
                                              ),
                                            ),
                                            if (onOpenDetail != null)
                                              const SizedBox(width: 22),
                                          ],
                                        ),
                                        const SizedBox(height: 5),
                                        Wrap(
                                          spacing: 5,
                                          runSpacing: 4,
                                          children: [
                                            if (node.sessionCount > 1)
                                              _MiniBadge(
                                                label:
                                                    '${node.sessionCount} 连接',
                                                fg: c.textSecondary,
                                                bg: c.surfaceSubtle,
                                              ),
                                            if (node.projectName.isNotEmpty)
                                              _MiniBadge(
                                                label:
                                                    node.projectIds.length > 1
                                                        ? '${node.projectName} +${node.projectIds.length - 1}'
                                                        : node.projectName,
                                                dotColor: projColor,
                                                fg: projColor,
                                                bg: projColor.withValues(
                                                  alpha: c.isDark ? 0.18 : 0.10,
                                                ),
                                              )
                                            else
                                              _MiniBadge(
                                                label: '全局路由',
                                                fg: c.textTertiary,
                                                bg: c.surfaceSubtle,
                                              ),
                                            if (node.pendingSync)
                                              _MiniBadge(
                                                label: '待更新',
                                                fg: c.working,
                                                bg: c.workingSoft,
                                              ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 9),
                              const QingyaDashedDivider(),
                              const SizedBox(height: 8),
                              Row(
                                children: [
                                  Expanded(
                                    child: Row(
                                      children: [
                                        if (lastTool.isNotEmpty) ...[
                                          Flexible(
                                            child: Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                horizontal: 6,
                                                vertical: 2,
                                              ),
                                              decoration: BoxDecoration(
                                                color: highlighted
                                                    ? accentColor.withValues(
                                                        alpha: c.isDark
                                                            ? 0.16
                                                            : 0.09,
                                                      )
                                                    : c.surfaceSubtle,
                                                borderRadius:
                                                    BorderRadius.circular(
                                                  QingyaRadius.xs,
                                                ),
                                              ),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(
                                                    Icons
                                                        .subdirectory_arrow_right_rounded,
                                                    size: 11.5,
                                                    color: highlighted
                                                        ? accentColor
                                                        : c.textTertiary,
                                                  ),
                                                  const SizedBox(width: 3),
                                                  Flexible(
                                                    child: Text(
                                                      lastTool,
                                                      maxLines: 1,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                      style: qingyaMonoStyle(
                                                        size: 10.5,
                                                        color: highlighted
                                                            ? accentColor
                                                            : c.textSecondary,
                                                        tabular: false,
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ] else
                                          Flexible(
                                            child: Text(
                                              node.sessionCount > 1
                                                  ? '${node.sessionCount} 条活跃连接'
                                                  : '${node.toolCount} 工具',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 11,
                                                color: c.textTertiary,
                                                fontFeatures: kTabularFigures,
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    metaText,
                                    style: qingyaMonoStyle(
                                      size: 11,
                                      weight: isLiveExecuting
                                          ? FontWeight.w600
                                          : FontWeight.w500,
                                      color: isLiveExecuting
                                          ? c.primary
                                          : c.textTertiary,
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
              if (onOpenDetail != null)
                Positioned(
                  top: dense ? 4 : 6,
                  right: dense ? 4 : 6,
                  child: Material(
                    color: Colors.transparent,
                    child: Tooltip(
                      message: '查看代理连接详情（也可双击卡片）',
                      child: InkWell(
                        borderRadius: BorderRadius.circular(QingyaRadius.pill),
                        onTap: onOpenDetail,
                        child: Padding(
                          padding: const EdgeInsets.all(4),
                          child: Icon(
                            Icons.chevron_right_rounded,
                            size: dense ? 14.5 : 16,
                            color: c.textTertiary,
                          ),
                        ),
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

class _EmptyClientNodeCard extends StatelessWidget {
  const _EmptyClientNodeCard({
    required this.configuredClients,
    required this.onJumpToClients,
  });

  final int configuredClients;
  final VoidCallback onJumpToClients;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 13),
      decoration: BoxDecoration(
        color: c.card.withValues(alpha: c.isDark ? 0.72 : 0.88),
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(
          color: c.hairline.withValues(alpha: 0.6),
          width: 0.75,
        ),
        boxShadow: c.cardShadow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: c.surfaceSubtle,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(
                  Icons.cable_rounded,
                  size: 15,
                  color: c.textTertiary,
                ),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  '等待客户端连入',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            configuredClients > 0
                ? '已配置 $configuredClients 个客户端，在编程助手中开启对话后会自动连接。'
                : '尚未接入客户端，一键写入配置即可共用网关工具。',
            style: TextStyle(
              fontSize: 11.5,
              height: 1.48,
              color: c.textTertiary,
            ),
          ),
          const SizedBox(height: 8),
          InkWell(
            borderRadius: BorderRadius.circular(QingyaRadius.xs),
            onTap: onJumpToClients,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Text(
                configuredClients > 0 ? '查看客户端 ›' : '前往接入客户端 ›',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: c.primary,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 中心轻芽网关核心枢纽：保留标志性圆形徽标形态，采用精工黑曜石/陶瓷光学表圈与克制柔和呼吸感。
class _GatewayHubNode extends StatelessWidget {
  const _GatewayHubNode({
    required this.emblemKey,
    required this.clock,
    required this.endpointPath,
    required this.gatewayRunning,
    required this.gatewayStateLabel,
    required this.pulsing,
    required this.pulseColor,
    this.calloutTool,
    this.calloutMeta,
    this.calloutColor,
    this.spacious = false,
    this.ultraSpacious = false,
    this.routeSummary,
  });

  final GlobalKey emblemKey;
  final McpRoutingAnimationClock clock;
  final String endpointPath;
  final bool gatewayRunning;
  final String gatewayStateLabel;
  final bool pulsing;
  final Color pulseColor;
  final String? calloutTool;
  final String? calloutMeta;
  final Color? calloutColor;
  final bool spacious;
  final bool ultraSpacious;
  final String? routeSummary;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final liveTeal = _routingOpticalTeal(c);
    final haloColor = pulsing
        ? pulseColor
        : (gatewayRunning ? liveTeal : c.border);
    final outerSize = ultraSpacious ? 116.0 : (spacious ? 96.0 : 72.0);
    final innerSize = ultraSpacious ? 86.0 : (spacious ? 72.0 : 56.0);
    final markSize = ultraSpacious ? 66.0 : (spacious ? 56.0 : 46.0);

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // 精工双层圆形光学底座：仅光环层直连动画时钟，静止态零重绘、调用中柔和呼吸
        SizedBox(
          key: emblemKey,
          width: outerSize,
          height: outerSize,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Positioned.fill(
                child: RepaintBoundary(
                  child: CustomPaint(
                    painter: _HubEmblemBezelPainter(
                      repaint: clock,
                      clock: clock,
                      palette: c,
                      haloColor: haloColor,
                      gatewayRunning: gatewayRunning,
                      pulsing: pulsing,
                    ),
                  ),
                ),
              ),
              Container(
                width: innerSize,
                height: innerSize,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    center: const Alignment(-0.25, -0.30),
                    radius: 1.05,
                    colors: c.isDark
                        ? [
                            Color.lerp(c.cardElevated, Colors.white, 0.04)!,
                            c.card,
                          ]
                        : [
                            Colors.white,
                            Color.lerp(c.card, c.surfaceSubtle, 0.45)!,
                          ],
                  ),
                  border: Border.all(
                    color: c.isDark
                        ? Colors.white.withValues(alpha: 0.12)
                        : c.hairline.withValues(alpha: 0.90),
                    width: 0.9,
                  ),
                  boxShadow: [
                    ...c.selectedShadow,
                    if (c.isDark)
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.48),
                        blurRadius: 16,
                        offset: const Offset(0, 6),
                      ),
                  ],
                ),
                child: ClipOval(
                  child: QingyaBrandMark(
                    size: markSize,
                    monochrome: !gatewayRunning,
                  ),
                ),
              ),
            ],
          ),
        ),
        SizedBox(height: ultraSpacious ? 16 : (spacious ? 13 : 11)),
        Text(
          '轻芽网关',
          style: TextStyle(
            fontSize: ultraSpacious ? 16 : (spacious ? 14.5 : 13.5),
            fontWeight: FontWeight.w700,
            color: c.textPrimary,
            letterSpacing: -0.25,
          ),
        ),
        SizedBox(height: ultraSpacious ? 7 : 5),
        Container(
          padding: EdgeInsets.symmetric(
            horizontal: ultraSpacious ? 11 : 9,
            vertical: ultraSpacious ? 3.5 : 2.5,
          ),
          decoration: BoxDecoration(
            color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.80 : 0.88),
            borderRadius: BorderRadius.circular(QingyaRadius.pill),
            border: Border.all(
              color: c.hairline.withValues(alpha: 0.72),
              width: 0.75,
            ),
          ),
          child: Text(
            endpointPath,
            style: qingyaMonoStyle(
              size: ultraSpacious ? 11.5 : 10.5,
              color: c.textSecondary,
              tabular: false,
            ),
          ),
        ),
        if (routeSummary != null && routeSummary!.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(
            routeSummary!,
            style: TextStyle(
              fontSize: ultraSpacious ? 11.5 : 11,
              fontWeight: FontWeight.w500,
              color: c.textTertiary,
              fontFeatures: kTabularFigures,
            ),
          ),
        ],
        if (gatewayStateLabel.isNotEmpty) ...[
          const SizedBox(height: 6),
          _MiniBadge(
            label: gatewayStateLabel,
            fg: c.working,
            bg: c.workingSoft,
          ),
        ],
        // 预留固定槽位显示悬停或脉冲时的工具流向胶囊，确保核心枢纽垂直位置完全静止不抖动
        SizedBox(
          height: 36,
          child: Center(
            child: AnimatedOpacity(
              duration: const Duration(milliseconds: 160),
              opacity:
                  calloutTool != null && calloutTool!.isNotEmpty ? 1.0 : 0.0,
              child: calloutTool != null && calloutTool!.isNotEmpty
                  ? Container(
                      constraints: const BoxConstraints(maxWidth: 204),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color:
                            c.card.withValues(alpha: c.isDark ? 0.94 : 0.98),
                        borderRadius: BorderRadius.circular(QingyaRadius.pill),
                        border: Border.all(
                          color: (calloutColor ?? liveTeal)
                              .withValues(alpha: 0.42),
                          width: 0.9,
                        ),
                        boxShadow: c.selectedShadow,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 5.5,
                            height: 5.5,
                            decoration: BoxDecoration(
                              color: calloutColor ?? liveTeal,
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              calloutTool!,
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
                          if (calloutMeta != null &&
                              calloutMeta!.isNotEmpty) ...[
                            const SizedBox(width: 6),
                            Text(
                              calloutMeta!,
                              style: qingyaMonoStyle(
                                size: 10,
                                color: calloutColor ?? c.textTertiary,
                              ),
                            ),
                          ],
                        ],
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          ),
        ),
      ],
    );
  }
}

/// 圆形网关表圈绘制器：克制微光外圈 + 顶部镜面高光弧 + 调用态柔和呼吸。
class _HubEmblemBezelPainter extends CustomPainter {
  const _HubEmblemBezelPainter({
    required Listenable repaint,
    required this.clock,
    required this.palette,
    required this.haloColor,
    required this.gatewayRunning,
    required this.pulsing,
  }) : super(repaint: repaint);

  final McpRoutingAnimationClock clock;
  final QingyaPalette palette;
  final Color haloColor;
  final bool gatewayRunning;
  final bool pulsing;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.width / 2;
    final breath = pulsing ? clock.breath : 0.0;
    final baseSurface = palette.isDark
        ? Color.lerp(palette.card, palette.scaffold, 0.25)!
        : palette.card.withValues(alpha: 0.92);

    // 1. 精工底座渐变填充（弱化绿色底染，保留冷润光学质感）
    final tintAlpha = pulsing
        ? (palette.isDark ? 0.16 + 0.08 * breath : 0.10 + 0.05 * breath)
        : (gatewayRunning
            ? (palette.isDark ? 0.08 : 0.05)
            : (palette.isDark ? 0.03 : 0.02));
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            haloColor.withValues(alpha: tintAlpha),
            baseSurface,
          ],
          stops: const [0.0, 1.0],
        ).createShader(Rect.fromCircle(center: center, radius: radius)),
    );

    // 2. 外圈精密金属/光学边框
    final borderColor = pulsing
        ? haloColor.withValues(
            alpha: (palette.isDark ? 0.56 + 0.24 * breath : 0.44 + 0.20 * breath)
                .clamp(0.0, 0.9),
          )
        : (gatewayRunning
            ? Color.lerp(palette.hairline, haloColor, palette.isDark ? 0.42 : 0.30)!
                .withValues(alpha: palette.isDark ? 0.72 : 0.62)
            : palette.hairline.withValues(alpha: 0.55));
    canvas.drawCircle(
      center,
      radius - 0.7,
      Paint()
        ..color = borderColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = pulsing ? 1.45 : 1.05,
    );

    // 3. 顶部极细受光高光弧（增添精工表圈立体感）
    final specRect = Rect.fromCircle(center: center, radius: radius - 1.6);
    canvas.drawArc(
      specRect,
      -math.pi * 0.78,
      math.pi * 0.56,
      false,
      Paint()
        ..color = (palette.isDark ? Colors.white : haloColor)
            .withValues(alpha: palette.isDark ? 0.16 : 0.14)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.9
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(covariant _HubEmblemBezelPainter oldDelegate) {
    return oldDelegate.palette != palette ||
        oldDelegate.haloColor != haloColor ||
        oldDelegate.gatewayRunning != gatewayRunning ||
        oldDelegate.pulsing != pulsing;
  }
}

class _ServiceNodeCard extends StatelessWidget {
  const _ServiceNodeCard({
    required this.node,
    required this.highlighted,
    required this.dimmed,
    required this.accentColor,
    this.spacious = false,
    this.dense = false,
    this.onHoverChanged,
    this.onTap,
  });

  final _ServiceNodeData node;
  final bool highlighted;
  final bool dimmed;
  final Color accentColor;
  final bool spacious;
  final bool dense;
  final ValueChanged<bool>? onHoverChanged;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final liveTeal = _routingOpticalTeal(c);
    final transportTag = mcpTransportLabel(node.transport).toUpperCase();
    final subLabel = node.toolCount > 0
        ? '$transportTag · ${node.toolCount} 工具'
        : transportTag;
    final Color? leftBarColor = highlighted
        ? accentColor
        : (node.isFailed
            ? c.confirm
            : (node.isRunning ? liveTeal : null));

    return MouseRegion(
      onEnter: (_) => onHoverChanged?.call(true),
      onExit: (_) => onHoverChanged?.call(false),
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 180),
        opacity: dimmed ? 0.40 : (node.enabled ? 1.0 : 0.68),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          decoration: BoxDecoration(
            color: highlighted
                ? (c.isDark ? c.cardElevated : c.card)
                : c.card.withValues(alpha: c.isDark ? 0.88 : 0.98),
            borderRadius: BorderRadius.circular(QingyaRadius.md),
            border: Border.all(
              color: highlighted
                  ? accentColor.withValues(alpha: c.isDark ? 0.65 : 0.55)
                  : (node.isRunning
                      ? liveTeal.withValues(alpha: c.isDark ? 0.24 : 0.20)
                      : c.hairline.withValues(alpha: c.isDark ? 0.58 : 0.50)),
              width: highlighted ? 1.15 : 0.8,
            ),
            boxShadow: highlighted
                ? [
                    ...c.selectedShadow,
                    BoxShadow(
                      color:
                          accentColor.withValues(alpha: c.isDark ? 0.22 : 0.12),
                      blurRadius: 16,
                      spreadRadius: -3,
                    ),
                  ]
                : c.cardShadow,
          ),
          clipBehavior: Clip.antiAlias,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: onTap,
              child: Stack(
                children: [
                  if (c.isDark)
                    Positioned(
                      left: 0,
                      right: 0,
                      top: 0,
                      child: Container(height: 1, color: c.topHighlight),
                    ),
                  if (leftBarColor != null)
                    Positioned(
                      left: 0,
                      top: dense ? 8 : 11,
                      bottom: dense ? 8 : 11,
                      child: Container(
                        width: 2.5,
                        decoration: BoxDecoration(
                          color: leftBarColor.withValues(
                            alpha: highlighted ? 0.95 : 0.62,
                          ),
                          borderRadius: const BorderRadius.horizontal(
                            right: Radius.circular(2),
                          ),
                        ),
                      ),
                    ),
                  if (dense)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(11, 7.5, 11, 7.5),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Container(
                                width: 22,
                                height: 22,
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: c.surfaceSubtle,
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Icon(
                                  mcpServiceSemanticIcon(
                                    node.upstreamId,
                                    node.displayTitle,
                                    node.transport,
                                  ),
                                  size: 13,
                                  color: node.enabled
                                      ? c.textSecondary
                                      : c.offline,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  node.displayTitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12.4,
                                    fontWeight: FontWeight.w700,
                                    color: node.enabled
                                        ? c.textPrimary
                                        : c.textTertiary,
                                    letterSpacing: -0.15,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              _ServiceStatusIndicator(
                                enabled: node.enabled,
                                running: node.isRunning,
                                sleeping: node.isSleeping,
                                failed: node.isFailed,
                              ),
                            ],
                          ),
                          const SizedBox(height: 4.5),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  node.chipLabel.isNotEmpty
                                      ? node.chipLabel
                                      : subLabel,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: qingyaMonoStyle(
                                    size: 10.2,
                                    color: highlighted
                                        ? accentColor
                                        : c.textTertiary,
                                    tabular: false,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                node.rightMeta,
                                style: qingyaMonoStyle(
                                  size: 10.4,
                                  weight: node.liveCall != null
                                      ? FontWeight.w600
                                      : FontWeight.w500,
                                  color: node.liveCall != null
                                      ? c.primary
                                      : (node.isFailed
                                          ? c.confirm
                                          : c.textTertiary),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    )
                  else
                    Padding(
                      padding: spacious
                          ? const EdgeInsets.fromLTRB(14.5, 11, 14, 11)
                          : const EdgeInsets.fromLTRB(12, 8.5, 12, 8.5),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Container(
                                width: spacious ? 32 : 28,
                                height: spacious ? 32 : 28,
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: c.surfaceSubtle,
                                  borderRadius:
                                      BorderRadius.circular(spacious ? 9 : 8),
                                ),
                                child: Icon(
                                  mcpServiceSemanticIcon(
                                    node.upstreamId,
                                    node.displayTitle,
                                    node.transport,
                                  ),
                                  size: spacious ? 16 : 15,
                                  color: node.enabled
                                      ? c.textSecondary
                                      : c.offline,
                                ),
                              ),
                              SizedBox(width: spacious ? 11 : 9),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      node.displayTitle,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: spacious ? 13.8 : 13.2,
                                        fontWeight: FontWeight.w700,
                                        color: node.enabled
                                            ? c.textPrimary
                                            : c.textTertiary,
                                        letterSpacing: -0.15,
                                      ),
                                    ),
                                    const SizedBox(height: 2.5),
                                    Text(
                                      subLabel,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: c.textTertiary,
                                        fontFeatures: kTabularFigures,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 8),
                              Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: _ServiceStatusIndicator(
                                  enabled: node.enabled,
                                  running: node.isRunning,
                                  sleeping: node.isSleeping,
                                  failed: node.isFailed,
                                ),
                              ),
                            ],
                          ),
                          SizedBox(height: spacious ? 8 : 6.5),
                          const QingyaDashedDivider(),
                          SizedBox(height: spacious ? 7.5 : 6),
                          Row(
                            children: [
                              Expanded(
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  child: node.chipLabel.isNotEmpty
                                      ? Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6.5,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color: highlighted
                                                ? accentColor.withValues(
                                                    alpha:
                                                        c.isDark ? 0.16 : 0.09,
                                                  )
                                                : c.surfaceSubtle,
                                            borderRadius: BorderRadius.circular(
                                              QingyaRadius.xs,
                                            ),
                                          ),
                                          child: Text(
                                            node.chipLabel,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: qingyaMonoStyle(
                                              size: 10.5,
                                              color: highlighted
                                                  ? accentColor
                                                  : c.textSecondary,
                                              tabular: false,
                                            ),
                                          ),
                                        )
                                      : Text(
                                          node.isLocalOnly ? '仅此设备' : '全局服务',
                                          style: TextStyle(
                                            fontSize: 10.5,
                                            color: c.textTertiary,
                                          ),
                                        ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                node.rightMeta,
                                style: qingyaMonoStyle(
                                  size: 11,
                                  weight: node.liveCall != null
                                      ? FontWeight.w600
                                      : FontWeight.w500,
                                  color: node.liveCall != null
                                      ? c.primary
                                      : (node.isFailed
                                          ? c.confirm
                                          : c.textTertiary),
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

class _ProjectGroupNodeCard extends StatelessWidget {
  const _ProjectGroupNodeCard({
    required this.node,
    required this.expanded,
    required this.highlighted,
    required this.dimmed,
    required this.accentColor,
    this.spacious = false,
    this.dense = false,
    required this.onToggleExpand,
    this.onHoverChanged,
    required this.onTapMember,
  });

  final _ProjectGroupNodeData node;
  final bool expanded;
  final bool highlighted;
  final bool dimmed;
  final Color accentColor;
  final bool spacious;
  final bool dense;
  final VoidCallback onToggleExpand;
  final ValueChanged<bool>? onHoverChanged;
  final ValueChanged<_ServiceNodeData> onTapMember;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final projAccent = node.projectColor ?? _routingOpticalTeal(c);

    return MouseRegion(
      onEnter: (_) => onHoverChanged?.call(true),
      onExit: (_) => onHoverChanged?.call(false),
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 180),
        opacity: dimmed ? 0.40 : 1.0,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          decoration: BoxDecoration(
            color: highlighted
                ? (c.isDark ? c.cardElevated : c.card)
                : c.card.withValues(alpha: c.isDark ? 0.92 : 0.98),
            borderRadius: BorderRadius.circular(QingyaRadius.md),
            border: Border.all(
              color: highlighted
                  ? accentColor.withValues(alpha: c.isDark ? 0.65 : 0.55)
                  : c.hairline.withValues(alpha: c.isDark ? 0.55 : 0.50),
              width: highlighted ? 1.15 : 0.75,
            ),
            boxShadow: highlighted
                ? [
                    ...c.selectedShadow,
                    BoxShadow(
                      color:
                          accentColor.withValues(alpha: c.isDark ? 0.22 : 0.12),
                      blurRadius: 16,
                      spreadRadius: -3,
                    ),
                  ]
                : c.cardShadow,
          ),
          clipBehavior: Clip.antiAlias,
          child: Material(
            color: Colors.transparent,
            child: Stack(
              children: [
                if (c.isDark)
                  Positioned(
                    left: 0,
                    right: 0,
                    top: 0,
                    child: Container(height: 1, color: c.topHighlight),
                  ),
                // 项目隔离专属色带，一眼区分项目服务组与全局服务
                Positioned(
                  left: 0,
                  top: 10,
                  bottom: 10,
                  child: Container(
                    width: 2.5,
                    decoration: BoxDecoration(
                      color: projAccent.withValues(alpha: 0.85),
                      borderRadius: const BorderRadius.horizontal(
                        right: Radius.circular(2),
                      ),
                    ),
                  ),
                ),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    InkWell(
                      onTap: onToggleExpand,
                      child: Padding(
                        padding: dense
                            ? const EdgeInsets.fromLTRB(12, 7.5, 10, 7.5)
                            : (spacious
                                ? const EdgeInsets.fromLTRB(15, 11, 12, 11)
                                : const EdgeInsets.fromLTRB(13, 8.5, 10, 8.5)),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              crossAxisAlignment: dense
                                  ? CrossAxisAlignment.center
                                  : CrossAxisAlignment.start,
                              children: [
                                Container(
                                  width: dense ? 24 : (spacious ? 32 : 28),
                                  height: dense ? 24 : (spacious ? 32 : 28),
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    color: projAccent.withValues(
                                      alpha: c.isDark ? 0.18 : 0.11,
                                    ),
                                    borderRadius: BorderRadius.circular(
                                      dense ? 6.5 : (spacious ? 9 : 8),
                                    ),
                                  ),
                                  child: Icon(
                                    Icons.layers_rounded,
                                    size: dense ? 13.5 : (spacious ? 16 : 15),
                                    color: projAccent,
                                  ),
                                ),
                                SizedBox(width: dense ? 8 : (spacious ? 11 : 9)),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        node.projectName,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: dense
                                              ? 12.4
                                              : (spacious ? 13.8 : 13.2),
                                          fontWeight: FontWeight.w700,
                                          color: c.textPrimary,
                                          letterSpacing: -0.15,
                                        ),
                                      ),
                                      if (!dense) ...[
                                        const SizedBox(height: 2),
                                        Text(
                                          '${node.totalTools} 工具 · ${node.readyCount}/${node.members.length} 就绪',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: c.textTertiary,
                                            fontFeatures: kTabularFigures,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Container(
                                  padding: EdgeInsets.symmetric(
                                    horizontal: dense ? 6 : 7,
                                    vertical: dense ? 2 : 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: projAccent.withValues(
                                      alpha: c.isDark ? 0.18 : 0.10,
                                    ),
                                    borderRadius: BorderRadius.circular(
                                      QingyaRadius.pill,
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        '${node.members.length} 服务',
                                        style: TextStyle(
                                          fontSize: dense ? 10 : 10.5,
                                          fontWeight: FontWeight.w600,
                                          color: projAccent,
                                          fontFeatures: kTabularFigures,
                                        ),
                                      ),
                                      const SizedBox(width: 2),
                                      Icon(
                                        expanded
                                            ? Icons.keyboard_arrow_up_rounded
                                            : Icons.keyboard_arrow_down_rounded,
                                        size: 14,
                                        color: projAccent,
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            SizedBox(height: dense ? 4.5 : 7),
                            Row(
                              children: [
                                Expanded(
                                  child: Align(
                                    alignment: Alignment.centerLeft,
                                    child: node.chipLabel.isNotEmpty
                                        ? Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 6.5,
                                              vertical: 2,
                                            ),
                                            decoration: BoxDecoration(
                                              color: c.surfaceSubtle,
                                              borderRadius:
                                                  BorderRadius.circular(
                                                QingyaRadius.xs,
                                              ),
                                            ),
                                            child: Text(
                                              node.chipLabel,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: qingyaMonoStyle(
                                                size: dense ? 10 : 10.5,
                                                color: c.textSecondary,
                                                tabular: false,
                                              ),
                                            ),
                                          )
                                        : Text(
                                            '项目隔离组',
                                            style: TextStyle(
                                              fontSize: 10.5,
                                              color: c.textTertiary,
                                            ),
                                          ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  node.rightMeta,
                                  style: qingyaMonoStyle(
                                    size: dense ? 10.4 : 11,
                                    weight: node.liveCall != null
                                        ? FontWeight.w600
                                        : FontWeight.w500,
                                    color: node.liveCall != null
                                        ? c.primary
                                        : c.textTertiary,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (expanded) ...[
                      Divider(height: 1, color: c.divider),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(11, 6, 10, 8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (var i = 0; i < node.members.length; i++) ...[
                              if (i > 0) const SizedBox(height: 4),
                              InkWell(
                                borderRadius:
                                    BorderRadius.circular(QingyaRadius.sm),
                                onTap: () => onTapMember(node.members[i]),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 5,
                                  ),
                                  child: Row(
                                    children: [
                                      _ServiceStatusIndicator(
                                        enabled: node.members[i].enabled,
                                        running: node.members[i].isRunning,
                                        sleeping: node.members[i].isSleeping,
                                        failed: node.members[i].isFailed,
                                      ),
                                      const SizedBox(width: 7),
                                      Expanded(
                                        child: Text(
                                          node.members[i].displayTitle,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w500,
                                            color: c.textPrimary,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        node.members[i].rightMeta,
                                        style: qingyaMonoStyle(
                                          size: 10.5,
                                          color: c.textTertiary,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _EmptyTargetNodeCard extends StatelessWidget {
  const _EmptyTargetNodeCard({
    required this.canImport,
    this.onOpenImport,
  });

  final bool canImport;
  final VoidCallback? onOpenImport;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 13),
      decoration: BoxDecoration(
        color: c.card.withValues(alpha: c.isDark ? 0.72 : 0.88),
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(
          color: c.hairline.withValues(alpha: 0.6),
          width: 0.75,
        ),
        boxShadow: c.cardShadow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: c.surfaceSubtle,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(
                  Icons.extension_outlined,
                  size: 15,
                  color: c.textTertiary,
                ),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  '还没有配置工具服务',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            canImport
                ? '导入本机已有 MCP 配置，或点右上角「添加服务」立即开始路由。'
                : '在桌面端导入或添加工具服务后，将在这里显示实时状态。',
            style: TextStyle(
              fontSize: 11.5,
              height: 1.48,
              color: c.textTertiary,
            ),
          ),
          if (canImport && onOpenImport != null) ...[
            const SizedBox(height: 8),
            InkWell(
              borderRadius: BorderRadius.circular(QingyaRadius.xs),
              onTap: onOpenImport,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Text(
                  '一键导入本机配置 ›',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.primary,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 右栏休眠/待命上游服务的折叠汇总卡片（点击展开全部休眠服务）。
class _DormantTargetsGroupCard extends StatelessWidget {
  const _DormantTargetsGroupCard({
    required this.count,
    required this.dense,
    required this.highlighted,
    required this.dimmed,
    this.onHoverChanged,
    required this.onTap,
  });

  final int count;
  final bool dense;
  final bool highlighted;
  final bool dimmed;
  final ValueChanged<bool>? onHoverChanged;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return MouseRegion(
      onEnter: (_) => onHoverChanged?.call(true),
      onExit: (_) => onHoverChanged?.call(false),
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 180),
        opacity: dimmed ? 0.36 : 1.0,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          decoration: BoxDecoration(
            color: highlighted
                ? (c.isDark ? c.cardElevated : c.card)
                : c.surfaceSubtle.withValues(alpha: c.isDark ? 0.56 : 0.72),
            borderRadius: BorderRadius.circular(QingyaRadius.md),
            border: Border.all(
              color: highlighted
                  ? c.border.withValues(alpha: c.isDark ? 0.90 : 0.85)
                  : c.hairline.withValues(alpha: c.isDark ? 0.52 : 0.62),
              width: highlighted ? 1.0 : 0.8,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: onTap,
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: dense ? 11 : 13,
                  vertical: dense ? 8.5 : 10,
                ),
                child: Row(
                  children: [
                    Container(
                      width: dense ? 22 : 26,
                      height: dense ? 22 : 26,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: c.card.withValues(alpha: c.isDark ? 0.65 : 0.9),
                        borderRadius: BorderRadius.circular(6.5),
                      ),
                      child: Icon(
                        Icons.bedtime_outlined,
                        size: dense ? 13 : 14.5,
                        color: c.textTertiary,
                      ),
                    ),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '休眠待命',
                            style: TextStyle(
                              fontSize: dense ? 12 : 12.6,
                              fontWeight: FontWeight.w600,
                              color: c.textSecondary,
                            ),
                          ),
                          Text(
                            '$count 项未激活上游 · 点击展开',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10.5,
                              color: c.textTertiary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    Icon(
                      Icons.expand_more_rounded,
                      size: 16,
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

/// 展开休眠待命分组后显示的顶部收起分割条。
class _DormantTargetsToggleStrip extends StatelessWidget {
  const _DormantTargetsToggleStrip({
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
        Expanded(child: Container(height: 1, color: c.divider)),
        const SizedBox(width: 8),
        Text(
          '休眠待命 · $count 项',
          style: TextStyle(
            fontSize: 10.5,
            fontWeight: FontWeight.w600,
            color: c.textTertiary,
            fontFeatures: kTabularFigures,
          ),
        ),
        const SizedBox(width: 6),
        InkWell(
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
          onTap: onCollapse,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '收起',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: c.textSecondary,
                  ),
                ),
                const SizedBox(width: 2),
                Icon(
                  Icons.expand_less_rounded,
                  size: 13.5,
                  color: c.textSecondary,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// 服务状态指示点：运行中通透冰青点、休眠/待命轻描边环、故障红点、停用灰点。
class _ServiceStatusIndicator extends StatelessWidget {
  const _ServiceStatusIndicator({
    required this.enabled,
    required this.running,
    required this.sleeping,
    required this.failed,
  });

  final bool enabled;
  final bool running;
  final bool sleeping;
  final bool failed;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final liveTeal = _routingOpticalTeal(c);
    if (!enabled) {
      return Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(color: c.offline, shape: BoxShape.circle),
      );
    }
    if (failed) {
      return Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(color: c.confirm, shape: BoxShape.circle),
      );
    }
    if (running) {
      return _SignalStatusDot(color: liveTeal, glowing: true, size: 7);
    }
    return Container(
      width: 8,
      height: 8,
      decoration: BoxDecoration(
        color: Colors.transparent,
        shape: BoxShape.circle,
        border: Border.all(
          color: sleeping
              ? liveTeal.withValues(alpha: 0.65)
              : c.border.withValues(alpha: 0.85),
          width: 1.5,
        ),
      ),
    );
  }
}

class _MiniBadge extends StatelessWidget {
  const _MiniBadge({
    required this.label,
    required this.fg,
    required this.bg,
    this.dotColor,
  });

  final String label;
  final Color fg;
  final Color bg;
  final Color? dotColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(QingyaRadius.xs),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (dotColor != null) ...[
            Container(
              width: 5,
              height: 5,
              decoration: BoxDecoration(
                color: dotColor,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 4),
          ],
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w500,
              color: fg,
              height: 1.2,
            ),
          ),
        ],
      ),
    );
  }
}

/// 无边框轻量上手引导条。
class _LiveRoutingQuickStart extends StatelessWidget {
  const _LiveRoutingQuickStart({
    required this.hasServices,
    required this.hasConfiguredClients,
    required this.desktopEdit,
    required this.machineOnline,
    required this.onTapImport,
    required this.onTapServices,
    required this.onTapClients,
  });

  final bool hasServices;
  final bool hasConfiguredClients;
  final bool desktopEdit;
  final bool machineOnline;
  final VoidCallback? onTapImport;
  final VoidCallback onTapServices;
  final VoidCallback onTapClients;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _FadingHairline(color: c.divider),
        const SizedBox(height: 14),
        Wrap(
          spacing: 14,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _step(
              c,
              done: hasServices,
              num: '1',
              label: '一键导入或添加工具服务',
              onTap: (desktopEdit && machineOnline)
                  ? (onTapImport ?? onTapServices)
                  : onTapServices,
            ),
            Icon(Icons.chevron_right_rounded, size: 15, color: c.textTertiary),
            _step(
              c,
              done: hasConfiguredClients,
              num: '2',
              label: '接入常用编程助手',
              onTap: onTapClients,
            ),
            Icon(Icons.chevron_right_rounded, size: 15, color: c.textTertiary),
            _step(
              c,
              done: hasServices && hasConfiguredClients,
              num: '3',
              label: '查看实时路由与调用轨迹',
              onTap: null,
            ),
          ],
        ),
      ],
    );
  }

  Widget _step(
    QingyaPalette c, {
    required bool done,
    required String num,
    required String label,
    required VoidCallback? onTap,
  }) {
    final content = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 20,
          height: 20,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: done ? c.doneSoft : c.surfaceSubtle,
            shape: BoxShape.circle,
          ),
          child: done
              ? Icon(Icons.check_rounded, size: 13, color: c.done)
              : Text(
                  num,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: c.textSecondary,
                  ),
                ),
        ),
        const SizedBox(width: 7),
        Text(
          label,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: done ? FontWeight.w400 : FontWeight.w600,
            color: done ? c.textTertiary : c.textPrimary,
            decoration: done ? TextDecoration.lineThrough : null,
          ),
        ),
      ],
    );
    if (onTap == null) return content;
    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.xs),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: content,
      ),
    );
  }
}

// =============================================================================
// 开放式氛围点阵、精密轨道环、光学贝塞尔曲线与连接端口绘制器
// =============================================================================

/// 静态背景层绘制器：全幅渐隐坐标点阵 + 十字光学基准轴 + 四层精密同心轨道环。
/// 包裹在 [RepaintBoundary] 内，滚动与流光动画帧完全零重绘。
class _RoutingBackdropPainter extends CustomPainter {
  const _RoutingBackdropPainter({
    required this.palette,
    required this.geometry,
    required this.gatewayRunning,
    this.spacious = false,
    this.ultraSpacious = false,
  });

  final QingyaPalette palette;
  final _MeasuredGeometry geometry;
  final bool gatewayRunning;
  final bool spacious;
  final bool ultraSpacious;

  Offset _resolveHubCenter(Size size) =>
      geometry.hubCenter ?? Offset(size.width / 2, size.height / 2 - 12);

  void _paintRadialDotField(
    Canvas canvas,
    Size size,
    Offset center,
    double hubR,
  ) {
    final step = ultraSpacious ? 28.0 : 24.0;
    final rx = math.max(180.0, size.width * (spacious ? 0.495 : 0.45));
    final ry = math.max(140.0, size.height * 0.495);
    final dotBase = palette.textTertiary;
    final maxAlpha = palette.isDark ? 0.22 : 0.18;
    final holeR = hubR + (ultraSpacious ? 14.0 : 10.0);

    final colStart = -((center.dx / step).floor());
    final colEnd = ((size.width - center.dx) / step).ceil();
    final rowStart = -((center.dy / step).floor());
    final rowEnd = ((size.height - center.dy) / step).ceil();

    final dotPaint = Paint();
    final crossPaint = Paint()
      ..strokeWidth = 0.75
      ..strokeCap = StrokeCap.round;

    for (var gx = colStart; gx <= colEnd; gx++) {
      final x = center.dx + gx * step;
      if (x < 0 || x > size.width) continue;
      final nx = (x - center.dx) / rx;
      if (nx * nx >= 1.0) continue;
      for (var gy = rowStart; gy <= rowEnd; gy++) {
        final y = center.dy + gy * step;
        if (y < 0 || y > size.height) continue;
        final ny = (y - center.dy) / ry;
        final d2 = nx * nx + ny * ny;
        if (d2 >= 1.0) continue;
        // 中心光环内部留空，避免点阵穿过轻芽标
        final dx = x - center.dx;
        final dy = y - center.dy;
        if (dx * dx + dy * dy < holeR * holeR) continue;
        final fade = (1.0 - d2) * (1.0 - d2);
        final alpha = maxAlpha * fade;
        if (alpha < 0.014) continue;
        if (spacious && gx % 4 == 0 && gy % 4 == 0 && alpha > 0.04) {
          crossPaint.color = dotBase.withValues(alpha: alpha * 1.12);
          const arm = 2.6;
          canvas.drawLine(Offset(x - arm, y), Offset(x + arm, y), crossPaint);
          canvas.drawLine(Offset(x, y - arm), Offset(x, y + arm), crossPaint);
        } else {
          dotPaint.color = dotBase.withValues(alpha: alpha);
          canvas.drawCircle(Offset(x, y), 1.05, dotPaint);
        }
      }
    }

    // 贯穿核心的极细光学水平 + 垂直十字基准轴线
    final axisHalfH = math.min(
      size.width * 0.47,
      ultraSpacious ? 960.0 : (spacious ? 680.0 : 340.0),
    );
    final axisColor = palette.border;
    canvas.drawLine(
      Offset(center.dx - axisHalfH, center.dy),
      Offset(center.dx + axisHalfH, center.dy),
      Paint()
        ..shader = ui.Gradient.linear(
          Offset(center.dx - axisHalfH, center.dy),
          Offset(center.dx + axisHalfH, center.dy),
          [
            axisColor.withValues(alpha: 0.0),
            axisColor.withValues(alpha: palette.isDark ? 0.20 : 0.22),
            axisColor.withValues(alpha: 0.0),
          ],
          const [0.0, 0.5, 1.0],
        )
        ..strokeWidth = 0.85,
    );

    if (spacious) {
      final axisHalfV =
          math.min(size.height * 0.45, ultraSpacious ? 480.0 : 320.0);
      canvas.drawLine(
        Offset(center.dx, center.dy - axisHalfV),
        Offset(center.dx, center.dy + axisHalfV),
        Paint()
          ..shader = ui.Gradient.linear(
            Offset(center.dx, center.dy - axisHalfV),
            Offset(center.dx, center.dy + axisHalfV),
            [
              axisColor.withValues(alpha: 0.0),
              axisColor.withValues(alpha: palette.isDark ? 0.16 : 0.18),
              axisColor.withValues(alpha: 0.0),
            ],
            const [0.0, 0.5, 1.0],
          )
          ..strokeWidth = 0.8,
      );
    }
  }

  void _paintDashedOrbit(
    Canvas canvas,
    Offset center,
    double radius,
    Color color, {
    int segments = 48,
  }) {
    final sweepStep = (math.pi * 2) / segments;
    final dashSweep = sweepStep * 0.34;
    final rect = Rect.fromCircle(center: center, radius: radius);
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.9
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < segments; i++) {
      canvas.drawArc(rect, i * sweepStep, dashSweep, false, paint);
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    final hubCenter = _resolveHubCenter(size);
    final hubR = geometry.hubRadius;

    // 1. 全幅开放式渐隐点阵与十字基准轴
    _paintRadialDotField(canvas, size, hubCenter, hubR);

    // 2. 四层精密同心轨道环（去过绿，改以中性冷银微染光学冰青）
    final liveTeal = _routingOpticalTeal(palette);
    final ringBase = gatewayRunning
        ? Color.lerp(palette.border, liveTeal, palette.isDark ? 0.18 : 0.14)!
        : palette.border;
    final r1 = hubR + (ultraSpacious ? 24.0 : (spacious ? 20.0 : 18.0));
    final r2 = hubR + (ultraSpacious ? 76.0 : (spacious ? 62.0 : 52.0));
    final r3 = hubR + (ultraSpacious ? 142.0 : (spacious ? 114.0 : 94.0));
    final r4 = hubR + (ultraSpacious ? 222.0 : 172.0);

    canvas.drawCircle(
      hubCenter,
      r1,
      Paint()
        ..color = ringBase.withValues(alpha: palette.isDark ? 0.42 : 0.44)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.95,
    );
    _paintDashedOrbit(
      canvas,
      hubCenter,
      r2,
      ringBase.withValues(alpha: palette.isDark ? 0.38 : 0.40),
      segments: spacious ? 60 : 44,
    );

    // 四向主刻度标尺 + 四对角微定位点
    final tickPaint = Paint()
      ..color = ringBase.withValues(alpha: palette.isDark ? 0.50 : 0.46)
      ..strokeWidth = 1.1
      ..strokeCap = StrokeCap.round;
    final diagDotPaint = Paint()
      ..color = ringBase.withValues(alpha: palette.isDark ? 0.42 : 0.40);
    for (var k = 0; k < 4; k++) {
      final ang = k * math.pi / 2;
      final tickHalf = ultraSpacious ? 6.5 : 5.0;
      canvas.drawLine(
        Offset(
          hubCenter.dx + math.cos(ang) * (r2 - tickHalf),
          hubCenter.dy + math.sin(ang) * (r2 - tickHalf),
        ),
        Offset(
          hubCenter.dx + math.cos(ang) * (r2 + tickHalf),
          hubCenter.dy + math.sin(ang) * (r2 + tickHalf),
        ),
        tickPaint,
      );
      final diagAng = ang + math.pi / 4;
      canvas.drawCircle(
        Offset(
          hubCenter.dx + math.cos(diagAng) * r2,
          hubCenter.dy + math.sin(diagAng) * r2,
        ),
        1.6,
        diagDotPaint,
      );
    }

    // 第三层轨道环 + 四象限高光括号弧
    canvas.drawCircle(
      hubCenter,
      r3,
      Paint()
        ..color = ringBase.withValues(alpha: palette.isDark ? 0.18 : 0.20)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.85,
    );
    final bracketRect = Rect.fromCircle(center: hubCenter, radius: r3);
    final bracketPaint = Paint()
      ..color = ringBase.withValues(alpha: palette.isDark ? 0.44 : 0.40)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.25
      ..strokeCap = StrokeCap.round;
    const bracketHalfSweep = 0.26;
    for (var k = 0; k < 4; k++) {
      final centerAng = k * math.pi / 2 + math.pi / 4;
      canvas.drawArc(
        bracketRect,
        centerAng - bracketHalfSweep,
        bracketHalfSweep * 2,
        false,
        bracketPaint,
      );
    }

    if (spacious) {
      canvas.drawCircle(
        hubCenter,
        r4,
        Paint()
          ..color = ringBase.withValues(alpha: palette.isDark ? 0.10 : 0.12)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.8,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _RoutingBackdropPainter oldDelegate) {
    return oldDelegate.palette != palette ||
        oldDelegate.gatewayRunning != gatewayRunning ||
        oldDelegate.spacious != spacious ||
        oldDelegate.ultraSpacious != ultraSpacious ||
        oldDelegate.geometry.hubCenter != geometry.hubCenter ||
        (oldDelegate.geometry.hubRadius - geometry.hubRadius).abs() > 0.5;
  }
}

/// 动态连线与呼吸光环层：直连连续时钟与滚动控制器，零 Widget 重建实现在途流光、回放脉冲与弧面分流。
class _TopologyCurvesPainter extends CustomPainter {
  const _TopologyCurvesPainter({
    required Listenable repaint,
    required this.clock,
    required this.palette,
    required this.geometry,
    required this.curveCache,
    required this.leftScrollCtrl,
    required this.rightScrollCtrl,
    required this.leftFadeNotifier,
    required this.rightFadeNotifier,
    required this.leftIds,
    required this.rightIds,
    required this.runningRightIds,
    this.recentRightIds = const {},
    required this.inFlightLeftIds,
    required this.inFlightRightIds,
    required this.leftWidth,
    required this.rightWidth,
    required this.focusLeftIds,
    required this.focusRightIds,
    required this.hasSpotlight,
    required this.activePulse,
    required this.effectivePulseTargetId,
    required this.gatewayRunning,
    required this.hasLiveClients,
    required this.hasTargets,
    this.spacious = false,
    this.ultraSpacious = false,
  }) : super(repaint: repaint);

  final McpRoutingAnimationClock clock;
  final QingyaPalette palette;
  final _MeasuredGeometry geometry;
  final _ScrollAwareRoutingCache curveCache;
  final ScrollController leftScrollCtrl;
  final ScrollController rightScrollCtrl;
  final ValueNotifier<({bool top, bool bottom})> leftFadeNotifier;
  final ValueNotifier<({bool top, bool bottom})> rightFadeNotifier;
  final List<String> leftIds;
  final List<String> rightIds;
  final Set<String> runningRightIds;
  final Set<String> recentRightIds;
  final Set<String> inFlightLeftIds;
  final Set<String> inFlightRightIds;
  final double leftWidth;
  final double rightWidth;
  final Set<String> focusLeftIds;
  final Set<String> focusRightIds;
  final bool hasSpotlight;
  final _RoutingPulse? activePulse;
  final String? effectivePulseTargetId;
  final bool gatewayRunning;
  final bool hasLiveClients;
  final bool hasTargets;
  final bool spacious;
  final bool ultraSpacious;

  Offset _resolveHubCenter(Size size) =>
      geometry.hubCenter ?? Offset(size.width / 2, size.height / 2 - 12);

  Color _pulseColor() {
    final p = activePulse;
    if (p == null) return _routingOpticalTeal(palette);
    if (p.isError) return palette.confirm;
    if (p.isBlocked) return palette.working;
    return _routingOpticalTeal(palette);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final hubCenter = _resolveHubCenter(size);
    final hubR = geometry.hubRadius;
    final liveTeal = _routingOpticalTeal(palette);
    final pulseAccent = _pulseColor();
    final pulseProgress = clock.pulseProgress;
    final hasInFlightRoute =
        inFlightLeftIds.isNotEmpty || inFlightRightIds.isNotEmpty;
    final isMotionActive = hasInFlightRoute || activePulse != null;
    final breath = isMotionActive ? clock.breath : 0.0;

    // 1. 网关中心克制双层柔光光晕（静息克制不刺眼，在途调用/回放时柔和呼吸）
    final auraColor = activePulse != null
        ? pulseAccent
        : (hasInFlightRoute
            ? palette.primary
            : (gatewayRunning ? liveTeal : palette.border));
    final baseAuraAlpha = activePulse != null || hasInFlightRoute
        ? (palette.isDark ? 0.13 + 0.06 * breath : 0.08 + 0.04 * breath)
        : (gatewayRunning
            ? (palette.isDark ? 0.085 : 0.05)
            : (palette.isDark ? 0.035 : 0.02));
    final outerAuraR = ultraSpacious ? 360.0 : (spacious ? 270.0 : 184.0);
    canvas.drawCircle(
      hubCenter,
      outerAuraR,
      Paint()
        ..shader = RadialGradient(
          colors: [
            auraColor.withValues(alpha: baseAuraAlpha),
            auraColor.withValues(alpha: baseAuraAlpha * 0.28),
            auraColor.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.44, 1.0],
        ).createShader(Rect.fromCircle(center: hubCenter, radius: outerAuraR)),
    );
    final innerAuraR = hubR * (2.05 + 0.14 * breath);
    canvas.drawCircle(
      hubCenter,
      innerAuraR,
      Paint()
        ..shader = RadialGradient(
          colors: [
            auraColor.withValues(alpha: baseAuraAlpha * 0.85),
            auraColor.withValues(alpha: 0.0),
          ],
        ).createShader(Rect.fromCircle(center: hubCenter, radius: innerAuraR)),
    );

    // 在途调用期间散发舒缓的周期呼吸扩散波纹
    if (hasInFlightRoute && activePulse == null) {
      final w = clock.breathWave;
      final eased = Curves.easeOutCubic.transform(w);
      final span = ultraSpacious ? 110.0 : (spacious ? 86.0 : 62.0);
      final alpha = (1.0 - eased) * (palette.isDark ? 0.24 : 0.18);
      if (alpha > 0.012) {
        canvas.drawCircle(
          hubCenter,
          hubR + eased * span,
          Paint()
            ..color = palette.primary.withValues(alpha: alpha)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.2,
        );
      }
    }

    // 单次调用完成/回放抵达核心时散发双层错峰扩散波纹
    if (activePulse != null && pulseProgress >= 0.34 && pulseProgress <= 0.86) {
      final waveSpan0 = ultraSpacious ? 156.0 : (spacious ? 120.0 : 90.0);
      final waveSpan1 = ultraSpacious ? 116.0 : (spacious ? 88.0 : 68.0);
      for (var wave = 0; wave < 2; wave++) {
        final offset = wave * 0.10;
        final raw = ((pulseProgress - 0.34 - offset) / 0.42).clamp(0.0, 1.0);
        if (raw <= 0 || raw >= 1) continue;
        final eased = Curves.easeOutCubic.transform(raw);
        final rippleR = hubR + eased * (wave == 0 ? waveSpan0 : waveSpan1);
        canvas.drawCircle(
          hubCenter,
          rippleR,
          Paint()
            ..color = pulseAccent
                .withValues(alpha: (1.0 - eased) * (wave == 0 ? 0.42 : 0.24))
            ..style = PaintingStyle.stroke
            ..strokeWidth = wave == 0 ? 1.65 : 1.1,
        );
      }
    }

    // 2. 从滚动感知缓存解析当前帧所有可见弧面曲线（静止帧零重算，滚动帧零延迟）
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
      size: size,
      geometry: geometry,
      leftIds: leftIds,
      rightIds: rightIds,
      leftWidth: leftWidth,
      rightWidth: rightWidth,
      leftScrollOffset: leftPos?.pixels ?? 0.0,
      rightScrollOffset: rightPos?.pixels ?? 0.0,
      leftScrollable: leftScrollable,
      rightScrollable: rightScrollable,
      leftFadeTop: leftFade.top,
      leftFadeBottom: leftFade.bottom,
      rightFadeTop: rightFade.top,
      rightFadeBottom: rightFade.bottom,
    );

    // 3. 左侧弧面光纤（代理 -> 圆形轻芽网关左弧面）
    for (var i = 0; i < leftIds.length; i++) {
      final id = leftIds[i];
      final link = resolved.left[id];
      if (link == null) continue;
      final isPulsed = activePulse != null && activePulse!.clientNodeId == id;
      final isFocused = focusLeftIds.contains(id);
      final isInFlight = inFlightLeftIds.contains(id);

      _drawStrand(
        canvas,
        link.curve,
        towardsHub: true,
        isPulsed: isPulsed,
        isFocused: isFocused,
        isInFlight: isInFlight,
        inFlightPhase: clock.phaseFor('L:$id', (0.12 + i * 0.29) % 1.0),
        isWarmRoute: gatewayRunning && hasLiveClients && id != '_empty',
        isRecentRoute: false,
        dimmed: hasSpotlight && !isFocused && !isPulsed,
        hasActiveEntities: hasLiveClients,
        edgeAlpha: link.edgeAlpha,
        pulseAccent: pulseAccent,
      );

      if (isPulsed && pulseProgress <= 0.50) {
        final t = Curves.easeInOutCubic
            .transform((pulseProgress / 0.46).clamp(0.0, 1.0));
        _drawDirectionalComet(
          canvas,
          link.curve,
          pulseAccent,
          _routingOpticalBright(palette, pulseAccent),
          phase: t,
          tailFraction: 0.30,
          intensity: link.edgeAlpha,
          highlighted: true,
        );
      }
    }

    // 4. 右侧弧面光纤（圆形轻芽网关右弧面 -> 上游服务/项目分组/休眠分组）
    for (var i = 0; i < rightIds.length; i++) {
      final id = rightIds[i];
      final link = resolved.right[id];
      if (link == null) continue;
      final isPulsed = activePulse != null && effectivePulseTargetId == id;
      final isFocused = focusRightIds.contains(id);
      final isInFlight = inFlightRightIds.contains(id);

      _drawStrand(
        canvas,
        link.curve,
        towardsHub: false,
        isPulsed: isPulsed,
        isFocused: isFocused,
        isInFlight: isInFlight,
        inFlightPhase: clock.phaseFor('R:$id', (0.34 + i * 0.23) % 1.0),
        isWarmRoute: gatewayRunning && runningRightIds.contains(id),
        isRecentRoute: gatewayRunning && recentRightIds.contains(id),
        dimmed: hasSpotlight && !isFocused && !isPulsed,
        hasActiveEntities: hasTargets,
        edgeAlpha: link.edgeAlpha,
        pulseAccent: pulseAccent,
      );

      if (isPulsed && pulseProgress >= 0.45) {
        final t = Curves.easeInOutCubic
            .transform(((pulseProgress - 0.45) / 0.51).clamp(0.0, 1.0));
        _drawDirectionalComet(
          canvas,
          link.curve,
          pulseAccent,
          _routingOpticalBright(palette, pulseAccent),
          phase: t,
          tailFraction: 0.30,
          intensity: link.edgeAlpha,
          highlighted: true,
        );
      }
    }
  }

  void _drawStrand(
    Canvas canvas,
    _SampledRoutingCurve curve, {
    required bool towardsHub,
    required bool isPulsed,
    required bool isFocused,
    required bool isInFlight,
    required double inFlightPhase,
    required bool isWarmRoute,
    required bool isRecentRoute,
    required bool dimmed,
    required bool hasActiveEntities,
    required double edgeAlpha,
    required Color pulseAccent,
  }) {
    final neutralRail = _routingNeutralRail(palette);
    final liveTeal = _routingOpticalTeal(palette);

    // 1. 在途实时调用：高亮底轨 + 持续双包渐变光学粒子流（彻底解决调用中静线不动的问题）
    if (isInFlight && !dimmed) {
      final col = palette.primary;
      final bright = _routingOpticalBright(palette, col);
      canvas.drawPath(
        curve.fullPath,
        Paint()
          ..color = col.withValues(
            alpha: (palette.isDark ? 0.16 : 0.11) * edgeAlpha,
          )
          ..style = PaintingStyle.stroke
          ..strokeWidth = isFocused ? 6.2 : 4.8
          ..strokeCap = StrokeCap.round,
      );
      canvas.drawPath(
        curve.fullPath,
        Paint()
          ..shader = ui.Gradient.linear(
            curve.from,
            curve.to,
            towardsHub
                ? [
                    col.withValues(alpha: 0.36 * edgeAlpha),
                    col.withValues(alpha: 0.78 * edgeAlpha),
                  ]
                : [
                    col.withValues(alpha: 0.78 * edgeAlpha),
                    col.withValues(alpha: 0.36 * edgeAlpha),
                  ],
          )
          ..style = PaintingStyle.stroke
          ..strokeWidth = isFocused ? 2.0 : 1.65
          ..strokeCap = StrokeCap.round,
      );
      _drawFlowChevron(
        canvas,
        curve,
        bright.withValues(alpha: 0.72 * edgeAlpha),
      );
      if (curve.totalLength >= 18) {
        final primaryTail =
            ((curve.totalLength * 0.28).clamp(34.0, 92.0) / curve.totalLength)
                .clamp(0.18, 0.38);
        _drawDirectionalComet(
          canvas,
          curve,
          col,
          bright,
          phase: inFlightPhase,
          tailFraction: primaryTail,
          intensity: (isFocused ? 1.0 : 0.92) * edgeAlpha,
          highlighted: isFocused,
        );
        _drawDirectionalComet(
          canvas,
          curve,
          col,
          bright,
          phase: (inFlightPhase + 0.5) % 1.0,
          tailFraction: primaryTail * 0.62,
          intensity: (isFocused ? 0.62 : 0.48) * edgeAlpha,
          highlighted: false,
        );
      }
      return;
    }

    // 2. 悬停聚焦或单次脉冲高亮
    if (isPulsed || isFocused) {
      final activeColor = isPulsed ? pulseAccent : palette.primary;
      canvas.drawPath(
        curve.fullPath,
        Paint()
          ..color = activeColor.withValues(
            alpha: (palette.isDark ? 0.22 : 0.14) * edgeAlpha,
          )
          ..style = PaintingStyle.stroke
          ..strokeWidth = 6.8
          ..strokeCap = StrokeCap.round,
      );
      canvas.drawPath(
        curve.fullPath,
        Paint()
          ..color =
              activeColor.withValues(alpha: (isPulsed ? 0.90 : 0.80) * edgeAlpha)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.0
          ..strokeCap = StrokeCap.round,
      );
      _drawFlowChevron(
        canvas,
        curve,
        activeColor.withValues(alpha: 0.90 * edgeAlpha),
      );
      return;
    }

    // 3. 常态三阶克制光学纤丝（去荧光绿，采用中性冷银微染冰青）
    final recentTint = Color.lerp(neutralRail, liveTeal, 0.30)!;
    final Color outerColor;
    final Color hubColor;
    final double outerAlpha;
    final double hubAlpha;
    final double strokeWidth;

    if (dimmed) {
      outerColor = palette.border;
      hubColor = palette.border;
      outerAlpha = 0.11 * edgeAlpha;
      hubAlpha = 0.18 * edgeAlpha;
      strokeWidth = 1.1;
    } else if (isWarmRoute) {
      outerColor =
          Color.lerp(neutralRail, liveTeal, palette.isDark ? 0.34 : 0.26)!;
      hubColor =
          Color.lerp(neutralRail, liveTeal, palette.isDark ? 0.62 : 0.48)!;
      outerAlpha = (palette.isDark ? 0.38 : 0.38) * edgeAlpha;
      hubAlpha = (palette.isDark ? 0.64 : 0.60) * edgeAlpha;
      strokeWidth = spacious ? 1.55 : 1.38;
    } else if (isRecentRoute) {
      outerColor = recentTint;
      hubColor =
          Color.lerp(recentTint, liveTeal, palette.isDark ? 0.30 : 0.22)!;
      outerAlpha = (palette.isDark ? 0.32 : 0.34) * edgeAlpha;
      hubAlpha = (palette.isDark ? 0.54 : 0.54) * edgeAlpha;
      strokeWidth = spacious ? 1.36 : 1.24;
    } else {
      outerColor = neutralRail;
      hubColor = neutralRail;
      outerAlpha =
          (hasActiveEntities ? (palette.isDark ? 0.24 : 0.32) : 0.14) *
              edgeAlpha;
      hubAlpha =
          (hasActiveEntities ? (palette.isDark ? 0.42 : 0.48) : 0.24) *
              edgeAlpha;
      strokeWidth = spacious ? 1.22 : 1.12;
    }

    if (!dimmed && hasActiveEntities && isWarmRoute) {
      canvas.drawPath(
        curve.fullPath,
        Paint()
          ..color = liveTeal.withValues(
            alpha: (palette.isDark ? 0.065 : 0.048) * edgeAlpha,
          )
          ..style = PaintingStyle.stroke
          ..strokeWidth = 4.4
          ..strokeCap = StrokeCap.round,
      );
    }

    canvas.drawPath(
      curve.fullPath,
      Paint()
        ..shader = ui.Gradient.linear(
          curve.from,
          curve.to,
          towardsHub
              ? [
                  outerColor.withValues(alpha: outerAlpha),
                  hubColor.withValues(alpha: hubAlpha),
                ]
              : [
                  hubColor.withValues(alpha: hubAlpha),
                  outerColor.withValues(alpha: outerAlpha),
                ],
        )
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round,
    );

    if (!dimmed && hasActiveEntities) {
      final chevronColor = isWarmRoute
          ? liveTeal.withValues(
              alpha: (palette.isDark ? 0.56 : 0.50) * edgeAlpha,
            )
          : (isRecentRoute
              ? recentTint.withValues(
                  alpha: (palette.isDark ? 0.46 : 0.42) * edgeAlpha,
                )
              : neutralRail.withValues(
                  alpha: (palette.isDark ? 0.34 : 0.36) * edgeAlpha,
                ));
      _drawFlowChevron(canvas, curve, chevronColor);
    }
  }

  /// 在预采样曲线中点绘制精致方向微标（O(1) 查表，零 computeMetrics 开销）。
  void _drawFlowChevron(
    Canvas canvas,
    _SampledRoutingCurve curve,
    Color color,
  ) {
    if (curve.totalLength < 44) return;
    final sample = curve.sampleAt(0.52);
    final pos = sample.pos;
    final angle = math.atan2(sample.tangent.dy, sample.tangent.dx);
    final wing = spacious ? 4.6 : 4.0;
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
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = spacious ? 1.3 : 1.18
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );
  }

  /// 绘制丝绸渐变衰减光学粒子彗星（沿实际切线弦向渐变，端头柔和起落吸收）。
  void _drawDirectionalComet(
    Canvas canvas,
    _SampledRoutingCurve curve,
    Color trailColor,
    Color brightColor, {
    required double phase,
    required double tailFraction,
    required double intensity,
    required bool highlighted,
  }) {
    if (intensity <= 0.02 || curve.totalLength < 12) return;
    final sHeadRaw = phase * (1.0 + tailFraction * 0.45);
    final sTailRaw = sHeadRaw - tailFraction;
    final sTail = sTailRaw.clamp(0.0, 1.0);
    final sHead = sHeadRaw.clamp(0.0, 1.0);
    if (sHead - sTail <= 0.008) return;

    final envIn = _routingSmoothStep(0.0, 0.08, sHeadRaw);
    final envOut = 1.0 - _routingSmoothStep(0.92, 1.0 + tailFraction * 0.45, sHeadRaw);
    final trailAlpha = (envIn * envOut * intensity).clamp(0.0, 1.0);
    if (trailAlpha <= 0.02) return;

    final segPath = curve.extractSubPath(sTail, sHead);
    final tailPos = curve.sampleAt(sTail).pos;
    final headPos = curve.sampleAt(sHead).pos;
    final hasGradientSpan = (headPos - tailPos).distance > 2.5;

    // 1. 柔光外鞘尾迹
    final bloomPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = highlighted ? 6.4 : 4.6
      ..strokeCap = StrokeCap.round;
    if (hasGradientSpan) {
      bloomPaint.shader = ui.Gradient.linear(
        tailPos,
        headPos,
        [
          trailColor.withValues(alpha: 0.0),
          trailColor.withValues(
            alpha: (palette.isDark ? 0.16 : 0.11) * trailAlpha,
          ),
          brightColor.withValues(
            alpha: (palette.isDark ? 0.26 : 0.18) * trailAlpha,
          ),
        ],
        const [0.0, 0.58, 1.0],
      );
    } else {
      bloomPaint.color = trailColor.withValues(alpha: 0.15 * trailAlpha);
    }
    canvas.drawPath(segPath, bloomPaint);

    // 2. 渐亮丝绸主光芯
    final corePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = highlighted ? 2.4 : 1.85
      ..strokeCap = StrokeCap.round;
    if (hasGradientSpan) {
      corePaint.shader = ui.Gradient.linear(
        tailPos,
        headPos,
        [
          trailColor.withValues(alpha: 0.0),
          trailColor.withValues(alpha: 0.60 * trailAlpha),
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

    // 3. 三层高光先导光子
    final headEnv = _routingSmoothStep(0.0, 0.07, sHeadRaw) *
        (1.0 - _routingSmoothStep(0.95, 1.05, sHeadRaw));
    final sparkAlpha = (headEnv * intensity).clamp(0.0, 1.0);
    if (sparkAlpha > 0.03) {
      canvas.drawCircle(
        headPos,
        highlighted ? 6.4 : 5.0,
        Paint()
          ..color = brightColor.withValues(
            alpha: (palette.isDark ? 0.24 : 0.18) * sparkAlpha,
          ),
      );
      canvas.drawCircle(
        headPos,
        highlighted ? 2.7 : 2.15,
        Paint()..color = brightColor.withValues(alpha: 0.90 * sparkAlpha),
      );
      canvas.drawCircle(
        headPos,
        highlighted ? 1.3 : 1.05,
        Paint()
          ..color = (palette.isDark ? Colors.white : const Color(0xFFF6FFFD))
              .withValues(alpha: 0.96 * sparkAlpha),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _TopologyCurvesPainter oldDelegate) {
    return oldDelegate.palette != palette ||
        !oldDelegate.geometry.closeTo(geometry) ||
        oldDelegate.hasSpotlight != hasSpotlight ||
        !setEquals(oldDelegate.focusLeftIds, focusLeftIds) ||
        !setEquals(oldDelegate.focusRightIds, focusRightIds) ||
        !setEquals(oldDelegate.inFlightLeftIds, inFlightLeftIds) ||
        !setEquals(oldDelegate.inFlightRightIds, inFlightRightIds) ||
        oldDelegate.activePulse != activePulse ||
        oldDelegate.effectivePulseTargetId != effectivePulseTargetId ||
        oldDelegate.gatewayRunning != gatewayRunning ||
        oldDelegate.hasLiveClients != hasLiveClients ||
        oldDelegate.hasTargets != hasTargets ||
        oldDelegate.spacious != spacious ||
        oldDelegate.ultraSpacious != ultraSpacious ||
        !setEquals(oldDelegate.runningRightIds, runningRightIds) ||
        !setEquals(oldDelegate.recentRightIds, recentRightIds) ||
        !listEquals(oldDelegate.leftIds, leftIds) ||
        !listEquals(oldDelegate.rightIds, rightIds);
  }
}

/// 前景端口层：在圆形轻芽网关左右弧面绘制精密光学汇流弧轨与分布式微插座，卡片端口随滚动零延迟跟随。
class _TopologyPortsPainter extends CustomPainter {
  const _TopologyPortsPainter({
    required Listenable repaint,
    required this.clock,
    required this.palette,
    required this.geometry,
    required this.curveCache,
    required this.leftScrollCtrl,
    required this.rightScrollCtrl,
    required this.leftFadeNotifier,
    required this.rightFadeNotifier,
    required this.leftIds,
    required this.rightIds,
    required this.leftWidth,
    required this.rightWidth,
    required this.runningRightIds,
    this.recentRightIds = const {},
    this.gatewayRunning = false,
    required this.hasLiveClients,
    required this.inFlightLeftIds,
    required this.inFlightRightIds,
    required this.focusLeftIds,
    required this.focusRightIds,
    required this.hasSpotlight,
    required this.activePulse,
    required this.effectivePulseTargetId,
    this.spacious = false,
  }) : super(repaint: repaint);

  final McpRoutingAnimationClock clock;
  final QingyaPalette palette;
  final _MeasuredGeometry geometry;
  final _ScrollAwareRoutingCache curveCache;
  final ScrollController leftScrollCtrl;
  final ScrollController rightScrollCtrl;
  final ValueNotifier<({bool top, bool bottom})> leftFadeNotifier;
  final ValueNotifier<({bool top, bool bottom})> rightFadeNotifier;
  final List<String> leftIds;
  final List<String> rightIds;
  final double leftWidth;
  final double rightWidth;
  final Set<String> runningRightIds;
  final Set<String> recentRightIds;
  final bool gatewayRunning;
  final bool hasLiveClients;
  final Set<String> inFlightLeftIds;
  final Set<String> inFlightRightIds;
  final Set<String> focusLeftIds;
  final Set<String> focusRightIds;
  final bool hasSpotlight;
  final _RoutingPulse? activePulse;
  final String? effectivePulseTargetId;
  final bool spacious;

  /// 在圆形枢纽单侧表圈边缘绘制极细光学汇流弧轨，将多个弧面分布微插座收拢为一个精密模块。
  void _drawArcBusbarRail(
    Canvas canvas,
    Offset center,
    double radius,
    List<double> angles,
    Color accent,
  ) {
    if (angles.length < 2) return;
    var minA = angles.first;
    var maxA = angles.first;
    for (final a in angles) {
      if (a < minA) minA = a;
      if (a > maxA) maxA = a;
    }
    final sweep = maxA - minA;
    if (sweep < 0.04) return;
    final rect = Rect.fromCircle(center: center, radius: radius);
    canvas.drawArc(
      rect,
      minA - 0.05,
      sweep + 0.10,
      false,
      Paint()
        ..color = Color.lerp(palette.hairline, accent, 0.34)!
            .withValues(alpha: palette.isDark ? 0.62 : 0.54)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.75
        ..strokeCap = StrokeCap.round,
    );
  }

  void _drawPortRing(
    Canvas canvas,
    Offset center, {
    required Color strokeColor,
    required double radius,
    double strokeWidth = 1.35,
    bool glowing = false,
    double pulseIntensity = 0.0,
    double alpha = 1.0,
    bool showInnerCore = false,
  }) {
    if (alpha <= 0.015) return;
    if (glowing || pulseIntensity > 0.05) {
      final glowAlpha =
          ((palette.isDark ? 0.15 : 0.11) + 0.22 * pulseIntensity) * alpha;
      canvas.drawCircle(
        center,
        radius + 2.4 + 2.0 * pulseIntensity,
        Paint()
          ..color = strokeColor.withValues(alpha: glowAlpha.clamp(0.0, 0.48)),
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
        ..color = strokeColor.withValues(alpha: alpha)
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth,
    );
    if (showInnerCore) {
      canvas.drawCircle(
        center,
        (radius * 0.36).clamp(1.05, 1.8),
        Paint()
          ..color = strokeColor.withValues(
            alpha: (0.62 + 0.38 * pulseIntensity) * alpha,
          ),
      );
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    final liveTeal = _routingOpticalTeal(palette);
    final pulseAccent = activePulse == null
        ? liveTeal
        : (activePulse!.isError
            ? palette.confirm
            : (activePulse!.isBlocked ? palette.working : liveTeal));
    final pulseProgress = clock.pulseProgress;
    final hasInFlight =
        inFlightLeftIds.isNotEmpty || inFlightRightIds.isNotEmpty;
    final breath = (hasInFlight || activePulse != null) ? clock.breath : 0.0;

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
      size: size,
      geometry: geometry,
      leftIds: leftIds,
      rightIds: rightIds,
      leftWidth: leftWidth,
      rightWidth: rightWidth,
      leftScrollOffset: leftPos?.pixels ?? 0.0,
      rightScrollOffset: rightPos?.pixels ?? 0.0,
      leftScrollable: leftScrollable,
      rightScrollable: rightScrollable,
      leftFadeTop: leftFade.top,
      leftFadeBottom: leftFade.bottom,
      rightFadeTop: rightFade.top,
      rightFadeBottom: rightFade.bottom,
    );

    final hubCenter =
        geometry.hubCenter ?? Offset(size.width / 2, size.height / 2 - 12);
    final dockRadius = math.max(18.0, geometry.hubRadius - 0.5);
    final hubAccent = activePulse != null
        ? pulseAccent
        : (hasInFlight
            ? palette.primary
            : (gatewayRunning ? liveTeal : palette.border));

    // 1. 圆形网关左弧面汇流轨与分布式微插座
    final leftCount = resolved.left.length;
    if (leftCount == 0) {
      _drawPortRing(
        canvas,
        Offset(hubCenter.dx - dockRadius, hubCenter.dy),
        strokeColor: hubAccent,
        radius: spacious ? 4.0 : 3.5,
        strokeWidth: 1.45,
      );
    } else {
      _drawArcBusbarRail(
        canvas,
        hubCenter,
        dockRadius,
        [for (final l in resolved.left.values) l.hubAngle],
        hubAccent,
      );
      final pinR =
          leftCount == 1 ? (spacious ? 4.1 : 3.6) : (leftCount >= 5 ? 2.7 : 3.2);
      final pinStroke = leftCount == 1 ? 1.5 : 1.3;

      for (final id in leftIds) {
        final link = resolved.left[id];
        if (link == null) continue;
        final isPulseSrc = activePulse?.clientNodeId == id;
        final focused = focusLeftIds.contains(id);
        final inFlight = inFlightLeftIds.contains(id);
        final warm = hasLiveClients && id != '_empty';
        final dim = hasSpotlight && !focused && !isPulseSrc;

        final col = isPulseSrc
            ? pulseAccent
            : (focused || inFlight
                ? palette.primary
                : (warm ? liveTeal.withValues(alpha: 0.85) : palette.border));
        final arrival = inFlight ? clock.leftSocketPulseFor(id) : 0.0;
        final pulse = !dim && (inFlight || isPulseSrc)
            ? (breath * 0.30 + arrival * 0.78 + (isPulseSrc ? 0.55 : 0.0))
                .clamp(0.0, 1.0)
            : 0.0;

        _drawPortRing(
          canvas,
          link.hubDock,
          strokeColor: col,
          radius: (focused || isPulseSrc) ? pinR + 0.45 : pinR,
          strokeWidth: pinStroke,
          glowing: !dim && (isPulseSrc || focused || inFlight || warm),
          pulseIntensity: pulse,
          alpha: (dim ? 0.24 : 1.0) * link.edgeAlpha,
          showInnerCore: !dim && (isPulseSrc || focused || inFlight || warm),
        );
      }
    }

    // 2. 圆形网关右弧面汇流轨与分布式微插座
    final rightCount = resolved.right.length;
    if (rightCount == 0) {
      _drawPortRing(
        canvas,
        Offset(hubCenter.dx + dockRadius, hubCenter.dy),
        strokeColor: hubAccent,
        radius: spacious ? 4.0 : 3.5,
        strokeWidth: 1.45,
      );
    } else {
      _drawArcBusbarRail(
        canvas,
        hubCenter,
        dockRadius,
        [for (final l in resolved.right.values) l.hubAngle],
        hubAccent,
      );
      final pinR = rightCount == 1
          ? (spacious ? 4.1 : 3.6)
          : (rightCount >= 5 ? 2.7 : 3.2);
      final pinStroke = rightCount == 1 ? 1.5 : 1.3;

      for (final id in rightIds) {
        final link = resolved.right[id];
        if (link == null) continue;
        final isPulseDst = activePulse != null && effectivePulseTargetId == id;
        final focused = focusRightIds.contains(id);
        final inFlight = inFlightRightIds.contains(id);
        final running = runningRightIds.contains(id);
        final recent = recentRightIds.contains(id);
        final dim = hasSpotlight && !focused && !isPulseDst;

        final recentStroke = Color.lerp(palette.border, liveTeal, 0.38)!;
        final col = isPulseDst
            ? pulseAccent
            : (focused || inFlight
                ? palette.primary
                : (running
                    ? liveTeal.withValues(alpha: 0.85)
                    : (recent ? recentStroke : palette.border)));
        final depart = inFlight ? clock.rightSocketPulseFor(id) : 0.0;
        final pulse = !dim && (inFlight || (isPulseDst && pulseProgress >= 0.42))
            ? (breath * 0.30 + depart * 0.78 + (isPulseDst ? 0.55 : 0.0))
                .clamp(0.0, 1.0)
            : 0.0;

        _drawPortRing(
          canvas,
          link.hubDock,
          strokeColor: col,
          radius: (focused || isPulseDst) ? pinR + 0.45 : pinR,
          strokeWidth: pinStroke,
          glowing: !dim && (isPulseDst || focused || inFlight || running),
          pulseIntensity: pulse,
          alpha: (dim ? 0.24 : 1.0) * link.edgeAlpha,
          showInnerCore: !dim && (isPulseDst || focused || inFlight || running),
        );
      }
    }

    // 3. 左栏代理卡片右边缘端口（随滚动同步并按边缘遮罩平滑淡出）
    for (final id in leftIds) {
      final link = resolved.left[id];
      if (link == null) continue;
      final active = activePulse?.clientNodeId == id;
      final focused = focusLeftIds.contains(id);
      final inFlight = inFlightLeftIds.contains(id);
      final warm = hasLiveClients && id != '_empty';
      final dim = hasSpotlight && !focused && !active;

      final col = active
          ? pulseAccent
          : (focused || inFlight
              ? palette.primary
              : (warm ? liveTeal.withValues(alpha: 0.84) : palette.border));
      _drawPortRing(
        canvas,
        link.cardPort,
        strokeColor: col,
        radius: (focused || active) ? 3.8 : 3.2,
        strokeWidth: 1.35,
        glowing: !dim && (active || focused || inFlight || warm),
        pulseIntensity: !dim && inFlight ? breath * 0.42 : 0.0,
        alpha: (dim ? 0.24 : 1.0) * link.edgeAlpha,
        showInnerCore: !dim && (active || focused || inFlight || warm),
      );
    }

    // 4. 右栏上游卡片左边缘端口
    for (final id in rightIds) {
      final link = resolved.right[id];
      if (link == null) continue;
      final isPulseTarget = activePulse != null && effectivePulseTargetId == id;
      final active = isPulseTarget && pulseProgress >= 0.45;
      final focused = focusRightIds.contains(id);
      final inFlight = inFlightRightIds.contains(id);
      final running = runningRightIds.contains(id);
      final recent = recentRightIds.contains(id);
      final dim = hasSpotlight && !focused && !isPulseTarget;

      final recentStroke = Color.lerp(palette.border, liveTeal, 0.38)!;
      final col = isPulseTarget
          ? pulseAccent
          : (focused || inFlight
              ? palette.primary
              : (running
                  ? liveTeal.withValues(alpha: 0.84)
                  : (recent ? recentStroke : palette.border)));
      _drawPortRing(
        canvas,
        link.cardPort,
        strokeColor: col,
        radius: (focused || isPulseTarget) ? 3.8 : 3.2,
        strokeWidth: 1.35,
        glowing: !dim && (isPulseTarget || focused || inFlight || running),
        pulseIntensity: !dim && inFlight ? breath * 0.42 : 0.0,
        alpha: (dim ? 0.24 : 1.0) * link.edgeAlpha,
        showInnerCore: !dim && (active || focused || inFlight || running),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _TopologyPortsPainter oldDelegate) {
    return oldDelegate.palette != palette ||
        !oldDelegate.geometry.closeTo(geometry) ||
        oldDelegate.hasSpotlight != hasSpotlight ||
        !setEquals(oldDelegate.focusLeftIds, focusLeftIds) ||
        !setEquals(oldDelegate.focusRightIds, focusRightIds) ||
        !setEquals(oldDelegate.inFlightLeftIds, inFlightLeftIds) ||
        !setEquals(oldDelegate.inFlightRightIds, inFlightRightIds) ||
        oldDelegate.activePulse != activePulse ||
        oldDelegate.effectivePulseTargetId != effectivePulseTargetId ||
        oldDelegate.gatewayRunning != gatewayRunning ||
        oldDelegate.hasLiveClients != hasLiveClients ||
        oldDelegate.spacious != spacious ||
        !setEquals(oldDelegate.runningRightIds, runningRightIds) ||
        !setEquals(oldDelegate.recentRightIds, recentRightIds) ||
        !listEquals(oldDelegate.leftIds, leftIds) ||
        !listEquals(oldDelegate.rightIds, rightIds);
  }
}

// =============================================================================
// 内部数据建模与匹配逻辑
// =============================================================================

class _MeasuredGeometry {
  const _MeasuredGeometry({
    this.hubCenter,
    this.hubRadius = 36,
    this.leftViewportRect,
    this.rightViewportRect,
    this.leftScrollOffset = 0.0,
    this.rightScrollOffset = 0.0,
    this.leftPorts = const {},
    this.rightPorts = const {},
  });

  const _MeasuredGeometry.empty()
      : hubCenter = null,
        hubRadius = 36,
        leftViewportRect = null,
        rightViewportRect = null,
        leftScrollOffset = 0.0,
        rightScrollOffset = 0.0,
        leftPorts = const {},
        rightPorts = const {};

  final Offset? hubCenter;
  final double hubRadius;
  final Rect? leftViewportRect;
  final Rect? rightViewportRect;
  final double leftScrollOffset;
  final double rightScrollOffset;
  final Map<String, Offset> leftPorts;
  final Map<String, Offset> rightPorts;

  bool closeTo(_MeasuredGeometry other) {
    if ((hubRadius - other.hubRadius).abs() > 0.5) return false;
    if ((leftScrollOffset - other.leftScrollOffset).abs() > 0.5) return false;
    if ((rightScrollOffset - other.rightScrollOffset).abs() > 0.5) return false;
    if (!_offsetClose(hubCenter, other.hubCenter)) return false;
    if (!_rectClose(leftViewportRect, other.leftViewportRect)) return false;
    if (!_rectClose(rightViewportRect, other.rightViewportRect)) return false;
    if (leftPorts.length != other.leftPorts.length ||
        rightPorts.length != other.rightPorts.length) {
      return false;
    }
    for (final e in leftPorts.entries) {
      if (!_offsetClose(e.value, other.leftPorts[e.key])) return false;
    }
    for (final e in rightPorts.entries) {
      if (!_offsetClose(e.value, other.rightPorts[e.key])) return false;
    }
    return true;
  }

  static bool _offsetClose(Offset? a, Offset? b) {
    if (a == null && b == null) return true;
    if (a == null || b == null) return false;
    return (a.dx - b.dx).abs() <= 0.6 && (a.dy - b.dy).abs() <= 0.6;
  }

  static bool _rectClose(Rect? a, Rect? b) {
    if (a == null && b == null) return true;
    if (a == null || b == null) return false;
    return (a.left - b.left).abs() <= 0.6 &&
        (a.top - b.top).abs() <= 0.6 &&
        (a.right - b.right).abs() <= 0.6 &&
        (a.bottom - b.bottom).abs() <= 0.6;
  }
}

class _RoutingPulse {
  const _RoutingPulse({
    required this.call,
    required this.clientNodeId,
    required this.targetNodeId,
    required this.isError,
    required this.isBlocked,
  });

  final MCPCallSummary call;
  final String? clientNodeId;
  final String? targetNodeId;
  final bool isError;
  final bool isBlocked;
}

class _LiveRoutingViewModel {
  const _LiveRoutingViewModel({
    required this.endpointUrl,
    required this.endpointPath,
    required this.machineOnline,
    required this.gatewayRunning,
    required this.hasPortConflict,
    required this.gatewayState,
    required this.configuredClientCount,
    required this.inFlightCount,
    required this.liveInFlight,
    required this.clients,
    required this.targets,
    required this.recentCalls,
  });

  final String endpointUrl;
  final String endpointPath;
  final bool machineOnline;
  final bool gatewayRunning;
  final bool hasPortConflict;
  final String gatewayState;
  final int configuredClientCount;
  final int inFlightCount;
  final List<MCPLiveCallEvent> liveInFlight;
  final List<_ClientNodeData> clients;
  final List<_TargetNodeData> targets;
  final List<MCPCallSummary> recentCalls;
}

class _ClientNodeData {
  const _ClientNodeData({
    required this.id,
    required this.title,
    required this.clientKind,
    required this.agentSlug,
    required this.projectId,
    required this.projectName,
    required this.projectColor,
    this.projectIds = const [],
    required this.inFlight,
    required this.pendingSync,
    required this.toolCount,
    this.sessionCount = 1,
    this.rawSessions = const [],
    this.liveCall,
    this.lastCall,
    this.latencyMs,
  });

  final String id;
  final String title;
  final String clientKind;
  final String agentSlug;
  final String projectId;
  final String projectName;
  final Color? projectColor;
  final List<String> projectIds;
  final bool inFlight;
  final bool pendingSync;
  final int toolCount;
  final int sessionCount;
  final List<MCPActiveSession> rawSessions;
  final MCPLiveCallEvent? liveCall;
  final MCPCallSummary? lastCall;
  final int? latencyMs;
}

({String key, String slug, String title}) _resolveAgentIdentity({
  required String clientKind,
  required String clientName,
}) {
  final slug = mcpClientAgentSlug(clientKind, fallbackName: clientName);
  if (slug.isNotEmpty && slug != 'unknown') {
    final fallback = clientName.trim().isNotEmpty
        ? clientName.trim()
        : mcpClientDisplayName(clientKind);
    return (
      key: 'agent:$slug',
      slug: slug,
      title: agentDisplayName(slug, emptyFallback: fallback),
    );
  }
  final fallback = clientName.trim().isNotEmpty
      ? clientName.trim()
      : (clientKind.trim().isNotEmpty ? clientKind.trim() : 'unknown');
  return (
    key: 'client:${fallback.toLowerCase()}',
    slug: 'unknown',
    title: fallback == 'unknown' ? '未知客户端' : fallback,
  );
}

sealed class _TargetNodeData {
  const _TargetNodeData({required this.id});
  final String id;
}

class _ServiceNodeData extends _TargetNodeData {
  const _ServiceNodeData({
    required super.id,
    required this.serviceId,
    required this.upstreamId,
    required this.displayTitle,
    required this.transport,
    required this.enabled,
    required this.isLocalOnly,
    required this.toolCount,
    required this.isRunning,
    required this.isSleeping,
    required this.isFailed,
    required this.chipLabel,
    required this.rightMeta,
    this.liveCall,
    this.lastCall,
  });

  final String serviceId;
  final String upstreamId;
  final String displayTitle;
  final String transport;
  final bool enabled;
  final bool isLocalOnly;
  final int toolCount;
  final bool isRunning;
  final bool isSleeping;
  final bool isFailed;
  final String chipLabel;
  final String rightMeta;
  final MCPLiveCallEvent? liveCall;
  final MCPCallSummary? lastCall;
}

class _ProjectGroupNodeData extends _TargetNodeData {
  const _ProjectGroupNodeData({
    required super.id,
    required this.projectId,
    required this.projectName,
    required this.projectColor,
    required this.members,
    required this.totalTools,
    required this.readyCount,
    required this.chipLabel,
    required this.rightMeta,
    this.liveCall,
  });

  final String projectId;
  final String projectName;
  final Color? projectColor;
  final List<_ServiceNodeData> members;
  final int totalTools;
  final int readyCount;
  final String chipLabel;
  final String rightMeta;
  final MCPLiveCallEvent? liveCall;
}

List<MCPCallSummary> _machineCallsFor(
  McpGatewayState state,
  MCPMachineOverviewItem? machine,
) {
  final all = state.callsPage?.items ?? const <MCPCallSummary>[];
  if (machine == null) return all;
  return all.where((c) => c.machineId == machine.machineId).toList();
}

_LiveRoutingViewModel _buildViewModel(
  McpGatewayState state,
  MCPMachineOverviewItem? machine, {
  List<MCPLiveCallEvent> liveInFlight = const [],
  List<MCPCallSummary> liveRecentCalls = const [],
}) {
  final detail =
      machine == null ? null : state.detailFor(machine.machineId);
  final summary = detail?.summary ?? machine?.summary;
  final scan = machine == null ? null : state.scanResults[machine.machineId];

  String endpointUrl;
  if (scan != null && scan.mcpBaseUrl.trim().isNotEmpty) {
    endpointUrl = scan.mcpBaseUrl.trim();
  } else if (summary != null && summary.listenAddr.trim().isNotEmpty) {
    final addr = summary.listenAddr.trim();
    endpointUrl = addr.startsWith('http') ? addr : 'http://$addr/mcp';
  } else {
    final host = detail?.override.listenHost.trim().isNotEmpty == true
        ? detail!.override.listenHost.trim()
        : kMCPDefaultListenHost;
    final port =
        detail?.override.listenPort ?? state.settings.defaultListenPort;
    endpointUrl = 'http://$host:$port/mcp';
  }
  final parsedUri = Uri.tryParse(endpointUrl);
  final endpointPath =
      (parsedUri != null && parsedUri.path.isNotEmpty) ? parsedUri.path : '/mcp';

  final projectsById = <String, MCPProject>{
    for (final p in state.config?.projects ?? const <MCPProject>[]) p.id: p,
  };
  final persistedCalls = _machineCallsFor(state, machine);
  final seenCallIds = <String>{};
  final recentCalls = <MCPCallSummary>[
    for (final c in liveRecentCalls)
      if ((machine == null || c.machineId == machine.machineId) &&
          seenCallIds.add(c.callId))
        c,
    for (final c in persistedCalls)
      if (seenCallIds.add(c.callId)) c,
  ];

  // 左侧：按代理类型（Agent）聚合活跃连接，彻底消除重连残留导致的重复会话卡片
  final activeSessions = detail?.activeSessions ?? const <MCPActiveSession>[];
  final groupedSessions = <String, List<MCPActiveSession>>{};
  final groupOrder = <String>[];
  final groupMeta = <String, ({String slug, String title, String clientKind})>{};
  var sessionInFlightTotal = 0;

  for (final sess in activeSessions) {
    sessionInFlightTotal += sess.inFlightCalls;
    final ident = _resolveAgentIdentity(
      clientKind: sess.clientKind,
      clientName: sess.clientName,
    );
    if (!groupedSessions.containsKey(ident.key)) {
      groupOrder.add(ident.key);
      groupedSessions[ident.key] = [];
      groupMeta[ident.key] = (
        slug: ident.slug,
        title: ident.title,
        clientKind: sess.clientKind.trim().isNotEmpty
            ? sess.clientKind.trim()
            : ident.slug,
      );
    }
    groupedSessions[ident.key]!.add(sess);
  }

  // 若实时通道收到了尚未出现在运行态快照里的代理调用，自动补齐对应代理节点以便立刻展示流向
  final liveOnlyEvents = <String, MCPLiveCallEvent>{};
  for (final ev in liveInFlight) {
    final ident = _resolveAgentIdentity(
      clientKind: ev.clientKind,
      clientName: ev.clientName,
    );
    if (!groupedSessions.containsKey(ident.key) &&
        !liveOnlyEvents.containsKey(ident.key)) {
      groupOrder.insert(0, ident.key);
      groupMeta[ident.key] = (
        slug: ident.slug,
        title: ident.title,
        clientKind: ev.clientKind.trim().isNotEmpty
            ? ev.clientKind.trim()
            : ident.slug,
      );
      liveOnlyEvents[ident.key] = ev;
    }
  }

  final clients = <_ClientNodeData>[];
  for (final key in groupOrder) {
    final meta = groupMeta[key]!;
    final sessions = List<MCPActiveSession>.from(
      groupedSessions[key] ?? const <MCPActiveSession>[],
    )..sort((a, b) {
        final ta = a.lastActiveAt ?? a.connectedAt ?? DateTime(1970);
        final tb = b.lastActiveAt ?? b.connectedAt ?? DateTime(1970);
        return tb.compareTo(ta);
      });

    MCPLiveCallEvent? liveCall;
    for (final ev in liveInFlight) {
      if (_resolveAgentIdentity(
            clientKind: ev.clientKind,
            clientName: ev.clientName,
          ).key ==
          key) {
        liveCall = ev;
        break;
      }
    }
    liveCall ??= liveOnlyEvents[key];

    MCPCallSummary? matchedCall;
    for (final call in recentCalls) {
      if (_resolveAgentIdentity(
            clientKind: call.clientKind,
            clientName: call.clientName,
          ).key ==
          key) {
        matchedCall = call;
        break;
      }
    }

    final projectIds = <String>[];
    for (final s in sessions) {
      final pid = s.projectId.trim();
      if (pid.isNotEmpty && !projectIds.contains(pid)) {
        projectIds.add(pid);
      }
    }
    if (projectIds.isEmpty && liveCall != null && liveCall.projectId.isNotEmpty) {
      projectIds.add(liveCall.projectId);
    }
    final primaryProjId = projectIds.isNotEmpty ? projectIds.first : '';
    final primaryProj =
        primaryProjId.isNotEmpty ? projectsById[primaryProjId] : null;
    final primaryProjName = primaryProj != null
        ? (primaryProj.name.isNotEmpty ? primaryProj.name : primaryProj.id)
        : primaryProjId;

    var maxTools = 0;
    var anyPendingSync = false;
    var anyInFlight = liveCall != null;
    for (final s in sessions) {
      if (s.toolCount > maxTools) maxTools = s.toolCount;
      if (s.pendingSync) anyPendingSync = true;
      if (s.inFlightCalls > 0) anyInFlight = true;
    }

    clients.add(
      _ClientNodeData(
        id: key,
        title: meta.title,
        clientKind: meta.clientKind,
        agentSlug: meta.slug,
        projectId: primaryProjId,
        projectName: primaryProjName,
        projectColor:
            primaryProj != null ? parseMcpHexColor(primaryProj.color) : null,
        projectIds: projectIds,
        inFlight: anyInFlight,
        pendingSync: anyPendingSync,
        toolCount: maxTools,
        sessionCount: sessions.isNotEmpty ? sessions.length : 1,
        rawSessions: sessions,
        liveCall: liveCall,
        lastCall: matchedCall,
        latencyMs: matchedCall?.durationMs,
      ),
    );
  }

  // 右侧：独立工具服务 + 项目分组
  final runtimes = detail?.upstreams ?? const <MCPUpstreamRuntime>[];
  final runtimeByServiceId = <String, MCPUpstreamRuntime>{
    for (final r in runtimes) r.serviceId: r,
  };
  final runtimeByUpstreamId = <String, MCPUpstreamRuntime>{
    for (final r in runtimes) r.upstreamId: r,
  };

  _ServiceNodeData buildServiceNode({
    required String serviceId,
    required String upstreamId,
    required String displayTitle,
    required String transport,
    required bool enabled,
    required bool isLocalOnly,
    required MCPUpstreamRuntime? runtime,
  }) {
    final toolCount = runtime != null
        ? (runtime.exposedTools > 0
            ? runtime.exposedTools
            : (runtime.totalTools > 0
                ? runtime.totalTools
                : runtime.tools.length))
        : 0;
    final st = runtime?.status ?? '';
    final health = runtime?.health ?? '';
    final isRunning = enabled &&
        (st == kMCPLifecycleRunning || health == kMCPUpstreamHealthRunning);
    final isSleeping = enabled && st == kMCPLifecycleSleeping;
    final isFailed = enabled &&
        (st == kMCPLifecycleFailed || health == kMCPUpstreamHealthOffline);

    MCPLiveCallEvent? liveCall;
    for (final ev in liveInFlight) {
      if (ev.serviceId == serviceId || ev.upstreamId == upstreamId) {
        liveCall = ev;
        break;
      }
    }

    MCPCallSummary? lastCall;
    for (final call in recentCalls) {
      if (call.serviceId == serviceId || call.upstreamId == upstreamId) {
        lastCall = call;
        break;
      }
    }

    String chipLabel = '';
    if (liveCall != null) {
      chipLabel = _compactToolName(liveCall.toolName, upstreamId);
    } else if (lastCall != null) {
      chipLabel = _compactToolName(lastCall.toolName, upstreamId);
    } else if (runtime != null && runtime.tools.isNotEmpty) {
      chipLabel = _compactToolName(runtime.tools.first.effectiveName, upstreamId);
    }

    final String rightMeta;
    if (liveCall != null) {
      rightMeta = '执行中';
    } else if (!enabled) {
      rightMeta = '已停用';
    } else if (isFailed) {
      rightMeta = '异常';
    } else if (isSleeping) {
      rightMeta = '已休眠';
    } else if (lastCall != null && lastCall.durationMs > 0) {
      rightMeta = formatDurationMs(lastCall.durationMs);
    } else if (isRunning) {
      rightMeta = '运行中';
    } else {
      rightMeta = '就绪';
    }

    return _ServiceNodeData(
      id: serviceId,
      serviceId: serviceId,
      upstreamId: upstreamId,
      displayTitle: displayTitle,
      transport: transport,
      enabled: enabled,
      isLocalOnly: isLocalOnly,
      toolCount: toolCount,
      isRunning: isRunning || liveCall != null,
      isSleeping: isSleeping && liveCall == null,
      isFailed: isFailed,
      chipLabel: chipLabel,
      rightMeta: rightMeta,
      liveCall: liveCall,
      lastCall: lastCall,
    );
  }

  final targets = <_TargetNodeData>[];
  final seenGlobalServiceIds = <String>{};

  for (final g in state.config?.upstreams ?? const <MCPUpstreamTemplate>[]) {
    if (!seenGlobalServiceIds.add(g.serviceId)) continue;
    final rt = runtimeByServiceId[g.serviceId] ?? runtimeByUpstreamId[g.id];
    targets.add(
      buildServiceNode(
        serviceId: g.serviceId,
        upstreamId: g.id,
        displayTitle: g.displayTitle,
        transport: g.transport,
        enabled: g.enabled,
        isLocalOnly: false,
        runtime: rt,
      ),
    );
  }

  for (final l
      in detail?.override.localUpstreams ?? const <MCPUpstreamTemplate>[]) {
    final rt = runtimeByServiceId[l.serviceId] ?? runtimeByUpstreamId[l.id];
    final node = buildServiceNode(
      serviceId: l.serviceId,
      upstreamId: l.id,
      displayTitle: l.displayTitle,
      transport: l.transport,
      enabled: l.enabled,
      isLocalOnly: true,
      runtime: rt,
    );
    final idx = targets.indexWhere((t) => t.id == l.serviceId);
    if (idx >= 0) {
      targets[idx] = node;
    } else {
      seenGlobalServiceIds.add(l.serviceId);
      targets.add(node);
    }
  }

  // 项目分组卡片（包含项目专属上游服务）
  final seenProjectServiceIds = <String>{};
  for (final proj in state.config?.projects ?? const <MCPProject>[]) {
    if (proj.upstreams.isEmpty) continue;
    final members = <_ServiceNodeData>[];
    for (final u in proj.upstreams) {
      final sid = mcpServiceId(proj.id, u.id);
      seenProjectServiceIds.add(sid);
      final rt = runtimeByServiceId[sid] ?? runtimeByUpstreamId[u.id];
      members.add(
        buildServiceNode(
          serviceId: sid,
          upstreamId: u.id,
          displayTitle: u.displayTitle,
          transport: u.transport,
          enabled: u.enabled,
          isLocalOnly: false,
          runtime: rt,
        ),
      );
    }
    final totalTools = members.fold<int>(0, (s, m) => s + m.toolCount);
    final readyCount =
        members.where((m) => m.enabled && !m.isFailed).length;

    MCPLiveCallEvent? projLiveCall;
    for (final m in members) {
      if (m.liveCall != null) {
        projLiveCall = m.liveCall;
        break;
      }
    }

    MCPCallSummary? projCall;
    for (final call in recentCalls) {
      if (call.projectId == proj.id &&
          members.any(
            (m) =>
                m.serviceId == call.serviceId ||
                m.upstreamId == call.upstreamId,
          )) {
        projCall = call;
        break;
      }
    }
    final chipLabel = projLiveCall != null
        ? '${projLiveCall.upstreamId} · ${_compactToolName(projLiveCall.toolName, projLiveCall.upstreamId)}'
        : (projCall != null
            ? '${projCall.upstreamId} · ${_compactToolName(projCall.toolName, projCall.upstreamId)}'
            : (members.isNotEmpty ? members.first.upstreamId : ''));
    final rightMeta = projLiveCall != null
        ? '执行中'
        : (projCall != null && projCall.durationMs > 0
            ? formatDurationMs(projCall.durationMs)
            : (readyCount > 0 ? '就绪' : '待命'));

    targets.add(
      _ProjectGroupNodeData(
        id: 'project:${proj.id}',
        projectId: proj.id,
        projectName: proj.name.isNotEmpty ? proj.name : proj.id,
        projectColor: parseMcpHexColor(proj.color),
        members: members,
        totalTools: totalTools,
        readyCount: readyCount,
        chipLabel: chipLabel,
        rightMeta: rightMeta,
        liveCall: projLiveCall,
      ),
    );
  }

  // 兜底补入运行态独有但不在模板中的上游服务
  for (final r in runtimes) {
    if (seenGlobalServiceIds.contains(r.serviceId) ||
        seenProjectServiceIds.contains(r.serviceId)) {
      continue;
    }
    targets.add(
      buildServiceNode(
        serviceId: r.serviceId,
        upstreamId: r.upstreamId,
        displayTitle: r.displayTitle,
        transport: r.transport,
        enabled: r.enabled,
        isLocalOnly: r.localOnly,
        runtime: r,
      ),
    );
  }

  final configuredClients =
      (detail?.clientStatuses ?? const []).where((e) => e.configured).length;
  final inFlightCount = math.max(
    liveInFlight.length,
    math.max(summary?.inFlightCalls ?? 0, sessionInFlightTotal),
  );

  return _LiveRoutingViewModel(
    endpointUrl: endpointUrl,
    endpointPath: endpointPath,
    machineOnline: machine?.online ?? false,
    gatewayRunning: summary?.isRunning ?? false,
    hasPortConflict: summary?.hasPortConflict ?? false,
    gatewayState: summary?.state ?? '',
    configuredClientCount: configuredClients,
    inFlightCount: inFlightCount,
    liveInFlight: liveInFlight,
    clients: clients,
    targets: targets,
    recentCalls: recentCalls,
  );
}

String? _matchClientIdForLiveEvent(
  MCPLiveCallEvent ev,
  List<_ClientNodeData> clients,
) {
  if (clients.isEmpty) return '_empty';
  final ident = _resolveAgentIdentity(
    clientKind: ev.clientKind,
    clientName: ev.clientName,
  );
  for (final c in clients) {
    if (c.id == ident.key) return c.id;
  }
  for (final c in clients) {
    if (ev.sessionId.isNotEmpty &&
        c.rawSessions.any((s) => s.sessionId == ev.sessionId)) {
      return c.id;
    }
  }
  return clients.first.id;
}

String? _matchTargetIdForLiveEvent(
  MCPLiveCallEvent ev,
  List<_TargetNodeData> targets,
) {
  if (targets.isEmpty) return '_empty';
  for (final t in targets) {
    if (t is _ServiceNodeData) {
      if (t.serviceId == ev.serviceId || t.upstreamId == ev.upstreamId) {
        return t.id;
      }
    } else if (t is _ProjectGroupNodeData) {
      if (t.members.any(
        (m) => m.serviceId == ev.serviceId || m.upstreamId == ev.upstreamId,
      )) {
        return t.id;
      }
    }
  }
  return targets.first.id;
}

String? _matchClientIdForCall(
  MCPCallSummary call,
  List<_ClientNodeData> clients,
) {
  if (clients.isEmpty) return '_empty';
  final ident = _resolveAgentIdentity(
    clientKind: call.clientKind,
    clientName: call.clientName,
  );
  for (final c in clients) {
    if (c.id == ident.key) return c.id;
  }
  for (final c in clients) {
    if (call.sessionId.isNotEmpty &&
        c.rawSessions.any((s) => s.sessionId == call.sessionId)) {
      return c.id;
    }
  }
  return clients.first.id;
}

String? _matchTargetIdForCall(
  MCPCallSummary call,
  List<_TargetNodeData> targets,
) {
  if (targets.isEmpty) return '_empty';
  for (final t in targets) {
    if (t is _ServiceNodeData) {
      if (t.serviceId == call.serviceId || t.upstreamId == call.upstreamId) {
        return t.id;
      }
    } else if (t is _ProjectGroupNodeData) {
      if (t.members.any(
        (m) => m.serviceId == call.serviceId || m.upstreamId == call.upstreamId,
      )) {
        return t.id;
      }
    }
  }
  return targets.first.id;
}

String _compactToolName(String toolName, String upstreamId) {
  final raw = toolName.trim();
  if (raw.isEmpty) return '';
  final prefix = '${upstreamId.trim()}__';
  if (upstreamId.isNotEmpty && raw.startsWith(prefix)) {
    return raw.substring(prefix.length);
  }
  final idx = raw.indexOf('__');
  if (idx > 0 && idx + 2 < raw.length) {
    return raw.substring(idx + 2);
  }
  return raw;
}
