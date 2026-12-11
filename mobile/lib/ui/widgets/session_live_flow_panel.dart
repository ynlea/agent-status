import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../domain/sprout_growth.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import 'common/agent_icon.dart';
import 'common/dashboard_card.dart';
import 'common/glass_surface.dart';
import 'common/model_icon.dart';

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
    required this.totalTps,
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
  final double totalTps;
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
        if (tps != null && tps > 0) workingTpsSum += tps;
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
      if (tps != null && tps > 0) acc.totalTps += tps;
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
      totalTps: acc.totalTps,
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
  } else if (workingTpsSum > 0) {
    heroValue = formatTps(workingTpsSum, withUnit: false);
    heroUnit = 'tok/s';
    heroLabel = '实时并发吞吐';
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
  double totalTps = 0;
}

/// 轻芽桌面宽屏「实时会话流向中枢」舞台：
/// 左栏活跃会话 ── 中央轻芽会话统计中枢 ── 右栏消耗去向（按模型 / 按项目 / 按设备）。
class SessionLiveFlowPanel extends StatefulWidget {
  const SessionLiveFlowPanel({
    super.key,
    required this.viewModel,
    required this.targetMode,
    required this.onSelectSession,
    this.sproutEnabled = true,
  });

  final SessionFlowViewModel viewModel;
  final SessionFlowTargetMode targetMode;
  final ValueChanged<Session> onSelectSession;
  final bool sproutEnabled;

  @override
  State<SessionLiveFlowPanel> createState() => _SessionLiveFlowPanelState();
}

class _SessionLiveFlowPanelState extends State<SessionLiveFlowPanel>
    with SingleTickerProviderStateMixin {
  static const int _maxVisibleLeft = 8;
  static const int _maxVisibleRight = 7;

  late final AnimationController _flowCtrl;

  final GlobalKey _stageKey = GlobalKey();
  final GlobalKey _hubKey = GlobalKey();
  final Map<String, GlobalKey> _leftKeys = {};
  final Map<String, GlobalKey> _rightKeys = {};

  _FlowGeometry _geometry = const _FlowGeometry.empty();
  bool _measureScheduled = false;

  String? _hoveredLeftId;
  String? _hoveredRightId;
  String? _pinnedRightId;
  bool _showAllLeft = false;
  bool _showAllRight = false;

  @override
  void initState() {
    super.initState();
    _flowCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2400),
      value: 0.36,
    );
    _scheduleMeasure();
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
      _showAllRight = false;
    }
    _syncFlowAnimation();
    _scheduleMeasure();
  }

  @override
  void dispose() {
    _flowCtrl.dispose();
    super.dispose();
  }

  void _syncFlowAnimation() {
    final reduced = QingyaMotion.isReduced(context);
    final visible = ShellBranchScope.isVisibleOf(context);
    final shouldRun = !reduced && visible && widget.viewModel.hasLiveCurves;
    if (shouldRun) {
      if (!_flowCtrl.isAnimating) {
        _flowCtrl.repeat();
      }
    } else {
      if (_flowCtrl.isAnimating) {
        _flowCtrl.stop();
      }
      if (_flowCtrl.value == 0.0) {
        _flowCtrl.value = 0.36;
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
    });
  }

  void _measureAnchors() {
    final stageObj = _stageKey.currentContext?.findRenderObject();
    if (stageObj is! RenderBox || !stageObj.hasSize) return;
    final origin = stageObj.localToGlobal(Offset.zero);

    Rect? hubRect;
    final hubObj = _hubKey.currentContext?.findRenderObject();
    if (hubObj is RenderBox && hubObj.hasSize) {
      final tl = hubObj.localToGlobal(Offset.zero) - origin;
      hubRect = tl & hubObj.size;
    }

    final leftPorts = <String, Offset>{};
    for (final entry in _leftKeys.entries) {
      final obj = entry.value.currentContext?.findRenderObject();
      if (obj is RenderBox && obj.hasSize) {
        final tl = obj.localToGlobal(Offset.zero) - origin;
        leftPorts[entry.key] = Offset(tl.dx + obj.size.width, tl.dy + obj.size.height / 2);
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

    final next = _FlowGeometry(
      hubRect: hubRect,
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
    List<SessionFlowTargetNode> visibleRight,
  ) {
    final focusLeft = <String>{};
    final focusRight = <String>{};
    String? calloutText;
    Color? calloutColor;

    if (_hoveredLeftId != null) {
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
              : (node.isWorking ? c.done : c.textTertiary);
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
            final tokText = t.totalTokens > 0
                ? ' · ${formatTokens(t.totalTokens)}'
                : '';
            calloutText = '${t.title} · ${t.sessionCount} 会话$tokText';
            calloutColor = t.hasWorking
                ? c.done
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

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final vm = widget.viewModel;
    final allLeft = vm.leftNodes;
    final allRight = vm.rightTargets;

    final visibleLeft = _showAllLeft || allLeft.length <= _maxVisibleLeft
        ? allLeft
        : allLeft.take(_maxVisibleLeft).toList();
    final hiddenLeftCount = allLeft.length - visibleLeft.length;

    final visibleRight = _showAllRight || allRight.length <= _maxVisibleRight
        ? allRight
        : allRight.take(_maxVisibleRight).toList();
    final hiddenRightCount = allRight.length - visibleRight.length;

    // 清理已经移出视口的旧 GlobalKey，避免引用堆积
    final activeLeftIds = {for (final n in visibleLeft) n.id};
    _leftKeys.removeWhere((k, _) => !activeLeftIds.contains(k));
    final activeRightIds = {for (final t in visibleRight) t.id};
    _rightKeys.removeWhere((k, _) => !activeRightIds.contains(k));

    final spotlight = _resolveSpotlight(c, visibleLeft, visibleRight);

    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = constraints.maxWidth;
        final ultraSpacious = maxWidth >= 1420;
        final spacious = maxWidth >= 1020;

        final leftWidth = (maxWidth * (ultraSpacious ? 0.255 : 0.285))
            .clamp(206.0, 344.0);
        final rightWidth = (maxWidth * (ultraSpacious ? 0.225 : 0.255))
            .clamp(186.0, 296.0);
        final hubWidth = ultraSpacious ? 248.0 : (spacious ? 232.0 : 206.0);
        final cardGap = ultraSpacious ? 11.0 : 9.0;
        final stageMinHeight = vm.hub.isDormant
            ? 310.0
            : (ultraSpacious ? 496.0 : (spacious ? 452.0 : 410.0));

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            NotificationListener<SizeChangedLayoutNotification>(
              onNotification: (_) {
                _scheduleMeasure();
                return false;
              },
              child: SizeChangedLayoutNotifier(
                child: Stack(
                  key: _stageKey,
                  clipBehavior: Clip.none,
                  children: [
                    // 1. 静态背景层：微点阵 + 十字刻度 + 水平光学轴 + 中枢柔和氛围光
                    Positioned.fill(
                      child: RepaintBoundary(
                        child: CustomPaint(
                          painter: _SessionFlowBackdropPainter(
                            palette: c,
                            geometry: _geometry,
                            isDormant: vm.hub.isDormant,
                            hasConfirm: vm.hub.confirmCount > 0,
                            hasWorking: vm.hub.workingCount > 0,
                            spacious: spacious,
                          ),
                        ),
                      ),
                    ),

                    // 2. 动态连线层：三次贝塞尔曲线 + 翠绿流光脉冲 + 琥珀虚线游走
                    Positioned.fill(
                      child: IgnorePointer(
                        child: RepaintBoundary(
                          child: AnimatedBuilder(
                            animation: _flowCtrl,
                            builder: (context, _) => CustomPaint(
                              painter: _SessionFlowCurvesPainter(
                                palette: c,
                                geometry: _geometry,
                                leftNodes: visibleLeft,
                                rightTargets: visibleRight,
                                focusLeftIds: spotlight.focusLeft,
                                focusRightIds: spotlight.focusRight,
                                hasSpotlight: spotlight.hasSpotlight,
                                progress: _flowCtrl.value,
                                spacious: spacious,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),

                    // 3. 三栏开放式主内容层
                    ConstrainedBox(
                      constraints: BoxConstraints(minHeight: stageMinHeight),
                      child: Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: spacious ? 4 : 2,
                          vertical: spacious ? 18 : 12,
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            // 左栏：活跃会话
                            SizedBox(
                              width: leftWidth,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  _FlowLaneHeader(
                                    label: '活跃会话',
                                    countText: '${allLeft.length} 条',
                                    accent: vm.hub.workingCount > 0
                                        ? c.done
                                        : (vm.hub.confirmCount > 0
                                            ? c.working
                                            : c.textTertiary),
                                  ),
                                  const SizedBox(height: 10),
                                  if (visibleLeft.isEmpty)
                                    const _DormantLanePlaceholder(
                                      title: '当前没有活跃会话',
                                      subtitle: '新的运行中任务会自动连入中枢',
                                    )
                                  else ...[
                                    for (var i = 0; i < visibleLeft.length; i++) ...[
                                      if (i > 0) SizedBox(height: cardGap),
                                      KeyedSubtree(
                                        key: _keyFor(_leftKeys, visibleLeft[i].id),
                                        child: _SessionFlowLeftCard(
                                          node: visibleLeft[i],
                                          compact: !spacious,
                                          highlighted: spotlight.focusLeft
                                              .contains(visibleLeft[i].id),
                                          dimmed: spotlight.hasSpotlight &&
                                              !spotlight.focusLeft
                                                  .contains(visibleLeft[i].id),
                                          onHoverChanged: (hover) {
                                            final next =
                                                hover ? visibleLeft[i].id : null;
                                            if (_hoveredLeftId != next) {
                                              setState(() => _hoveredLeftId = next);
                                            }
                                          },
                                          onTap: () => widget.onSelectSession(
                                            visibleLeft[i].session,
                                          ),
                                        ),
                                      ),
                                    ],
                                    if (hiddenLeftCount > 0 ||
                                        (_showAllLeft &&
                                            allLeft.length > _maxVisibleLeft)) ...[
                                      const SizedBox(height: 8),
                                      Align(
                                        alignment: Alignment.centerLeft,
                                        child: _ExpandOverflowPill(
                                          expanded: _showAllLeft,
                                          hiddenCount: hiddenLeftCount,
                                          unit: '条会话',
                                          onTap: () {
                                            setState(
                                              () => _showAllLeft = !_showAllLeft,
                                            );
                                            _scheduleMeasure();
                                          },
                                        ),
                                      ),
                                    ],
                                  ],
                                ],
                              ),
                            ),

                            // 中栏：轻芽会话统计中枢
                            Expanded(
                              child: Center(
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    KeyedSubtree(
                                      key: _hubKey,
                                      child: _SessionFlowHubCard(
                                        metrics: vm.hub,
                                        width: hubWidth,
                                        spacious: spacious,
                                        sproutEnabled: widget.sproutEnabled,
                                      ),
                                    ),
                                    const SizedBox(height: 10),
                                    // 固定高度悬停洞察槽位，确保核心卡片纵向位置纹丝不动
                                    SizedBox(
                                      height: 30,
                                      child: Center(
                                        child: AnimatedOpacity(
                                          duration: QingyaMotion.duration(
                                            context,
                                            QingyaMotion.fast,
                                          ),
                                          opacity: spotlight.calloutText != null
                                              ? 1.0
                                              : 0.0,
                                          child: spotlight.calloutText != null
                                              ? _HubCalloutPill(
                                                  text: spotlight.calloutText!,
                                                  dotColor:
                                                      spotlight.calloutColor ??
                                                          c.done,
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

                            // 右栏：消耗去向（模型 / 项目 / 设备）
                            SizedBox(
                              width: rightWidth,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  _FlowLaneHeader(
                                    label: widget.targetMode.laneTitleZh,
                                    countText: '${allRight.length} 路',
                                    alignEnd: true,
                                    accent: allRight.any((t) => t.hasWorking)
                                        ? c.done
                                        : c.textTertiary,
                                  ),
                                  const SizedBox(height: 10),
                                  if (visibleRight.isEmpty)
                                    const _DormantLanePlaceholder(
                                      title: '等待分流去向',
                                      subtitle: '有活跃任务时会自动聚合展示',
                                    )
                                  else ...[
                                    for (var i = 0; i < visibleRight.length; i++) ...[
                                      if (i > 0) SizedBox(height: cardGap),
                                      KeyedSubtree(
                                        key: _keyFor(_rightKeys, visibleRight[i].id),
                                        child: _SessionFlowRightCard(
                                          target: visibleRight[i],
                                          compact: !spacious,
                                          pinned: _pinnedRightId ==
                                              visibleRight[i].id,
                                          highlighted: spotlight.focusRight
                                              .contains(visibleRight[i].id),
                                          dimmed: spotlight.hasSpotlight &&
                                              !spotlight.focusRight
                                                  .contains(visibleRight[i].id),
                                          onHoverChanged: (hover) {
                                            final next =
                                                hover ? visibleRight[i].id : null;
                                            if (_hoveredRightId != next) {
                                              setState(() => _hoveredRightId = next);
                                            }
                                          },
                                          onTap: () {
                                            qingyaHapticSelection();
                                            setState(() {
                                              _pinnedRightId =
                                                  _pinnedRightId == visibleRight[i].id
                                                      ? null
                                                      : visibleRight[i].id;
                                            });
                                          },
                                        ),
                                      ),
                                    ],
                                    if (hiddenRightCount > 0 ||
                                        (_showAllRight &&
                                            allRight.length > _maxVisibleRight)) ...[
                                      const SizedBox(height: 8),
                                      Align(
                                        alignment: Alignment.centerRight,
                                        child: _ExpandOverflowPill(
                                          expanded: _showAllRight,
                                          hiddenCount: hiddenRightCount,
                                          unit: '项去向',
                                          onTap: () {
                                            setState(
                                              () => _showAllRight = !_showAllRight,
                                            );
                                            _scheduleMeasure();
                                          },
                                        ),
                                      ),
                                    ],
                                  ],
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),

                    // 4. 前景连接端口层：落点在中枢左右插座与卡片边缘的精密同心环
                    Positioned.fill(
                      child: IgnorePointer(
                        child: CustomPaint(
                          painter: _SessionFlowPortsPainter(
                            palette: c,
                            geometry: _geometry,
                            leftNodes: visibleLeft,
                            rightTargets: visibleRight,
                            focusLeftIds: spotlight.focusLeft,
                            focusRightIds: spotlight.focusRight,
                            hasSpotlight: spotlight.hasSpotlight,
                            isDormant: vm.hub.isDormant,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),

            // 5. 底部轻量语义图例与交互提示
            if (!vm.hub.isDormant)
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 2, 4, 4),
                child: _FlowLegendFooter(
                  pinnedTargetTitle: _pinnedRightId == null
                      ? null
                      : visibleRight
                          .where((t) => t.id == _pinnedRightId)
                          .map((t) => t.title)
                          .firstOrNull,
                  onClearPin: () => setState(() => _pinnedRightId = null),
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
  });

  final SessionFlowLeftNode node;
  final bool highlighted;
  final bool dimmed;
  final ValueChanged<bool> onHoverChanged;
  final VoidCallback onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final session = node.session;
    final isConfirm = node.isConfirm;
    final isWorking = node.isWorking;
    final accent = isConfirm
        ? c.working
        : (isWorking ? c.done : c.textTertiary);
    final statusSoft = isConfirm
        ? c.workingSoft
        : (isWorking ? c.doneSoft : c.surfaceSubtle);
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
                    top: 10,
                    bottom: 10,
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
                    padding: EdgeInsets.fromLTRB(
                      compact ? 11 : 13,
                      compact ? 9 : 10,
                      compact ? 10 : 12,
                      compact ? 8 : 9,
                    ),
                    child: Column(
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
                                borderRadius:
                                    BorderRadius.circular(QingyaRadius.pill),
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
                            fontSize: compact ? 12.5 : 13,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
                            height: 1.3,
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
                                  color: c.done,
                                ),
                              ),
                              if (node.tokens > 0) const SizedBox(width: 6),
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

/// 中央「轻芽会话中枢」卡片：致敬精密核心网关仪表，深浅双主题同源精修。
class _SessionFlowHubCard extends StatelessWidget {
  const _SessionFlowHubCard({
    required this.metrics,
    required this.width,
    required this.spacious,
    required this.sproutEnabled,
  });

  final SessionFlowHubMetrics metrics;
  final double width;
  final bool spacious;
  final bool sproutEnabled;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final dormant = metrics.isDormant;
    final hubBg = c.isDark ? const Color(0xFF151619) : c.card;
    final activeBorder = metrics.workingCount > 0
        ? c.done.withValues(alpha: c.isDark ? 0.30 : 0.28)
        : (metrics.confirmCount > 0
            ? c.working.withValues(alpha: c.isDark ? 0.34 : 0.30)
            : c.hairline);

    final glowColor = metrics.workingCount > 0
        ? c.done
        : (metrics.confirmCount > 0 ? c.working : c.border);

    return AnimatedContainer(
      duration: QingyaMotion.duration(context, QingyaMotion.standard),
      width: width,
      padding: EdgeInsets.fromLTRB(
        spacious ? 19 : 15,
        spacious ? 18 : 15,
        spacious ? 19 : 15,
        spacious ? 16 : 13,
      ),
      decoration: BoxDecoration(
        color: hubBg,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: dormant ? c.hairline : activeBorder,
          width: dormant ? 0.9 : 1.1,
        ),
        gradient: dormant
            ? null
            : RadialGradient(
                center: const Alignment(0, -1.0),
                radius: 1.3,
                colors: [
                  glowColor.withValues(alpha: c.isDark ? 0.095 : 0.055),
                  hubBg,
                ],
              ),
        boxShadow: [
          ...c.selectedShadow,
          if (!dormant)
            BoxShadow(
              color: glowColor.withValues(alpha: c.isDark ? 0.20 : 0.12),
              blurRadius: 36,
              spreadRadius: -6,
            ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 标题 + 呼吸信号点 + 轻芽微徽章
          Row(
            children: [
              QingyaBreathingDot(
                color: dormant
                    ? c.textTertiary
                    : (metrics.workingCount > 0 ? c.done : c.working),
                size: 7,
                breathing: !dormant &&
                    (metrics.workingCount > 0 || metrics.confirmCount > 0),
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  '轻芽会话中枢',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: spacious ? 13 : 12.5,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                    letterSpacing: -0.1,
                  ),
                ),
              ),
              if (sproutEnabled) ...[
                const SizedBox(width: 6),
                _HubSproutChip(
                  stage: metrics.sproutStage,
                  dormant: dormant,
                ),
              ],
            ],
          ),
          SizedBox(height: spacious ? 15 : 12),

          // 核心数字 KPI
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Flexible(
                child: Text(
                  metrics.heroValue,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: qingyaMonoStyle(
                    size: spacious ? 30 : 26,
                    weight: FontWeight.w700,
                    color: dormant ? c.textTertiary : c.textPrimary,
                    letterSpacing: -0.8,
                    height: 1.05,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Text(
                metrics.heroUnit,
                style: qingyaMonoStyle(
                  size: 11.5,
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
                    fontSize: 11,
                    color: c.textTertiary,
                  ),
                ),
              ),
              if (metrics.heroRightNote.isNotEmpty) ...[
                const SizedBox(width: 6),
                Text(
                  metrics.heroRightNote,
                  style: qingyaMonoStyle(
                    size: 10.5,
                    color: c.textTertiary,
                  ),
                ),
              ],
            ],
          ),

          Padding(
            padding: EdgeInsets.symmetric(vertical: spacious ? 13 : 11),
            child: Divider(
              height: 1,
              thickness: 0.8,
              color: c.hairline,
            ),
          ),

          // 三行精密遥测指标
          _HubMetricRow(
            label: '并发流',
            valueWidget: dormant
                ? Text(
                    '0 活跃',
                    style: qingyaMonoStyle(
                      size: 11.5,
                      color: c.textTertiary,
                    ),
                  )
                : Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '${metrics.workingCount}',
                        style: qingyaMonoStyle(
                          size: 12,
                          weight: FontWeight.w700,
                          color: metrics.workingCount > 0
                              ? c.done
                              : c.textTertiary,
                        ),
                      ),
                      Text(
                        ' 活跃',
                        style: TextStyle(
                          fontSize: 11,
                          color: c.textSecondary,
                        ),
                      ),
                      Text(
                        ' / ',
                        style: TextStyle(
                          fontSize: 11,
                          color: c.textTertiary,
                        ),
                      ),
                      Text(
                        '${metrics.confirmCount}',
                        style: qingyaMonoStyle(
                          size: 12,
                          weight: FontWeight.w700,
                          color: metrics.confirmCount > 0
                              ? c.working
                              : c.textTertiary,
                        ),
                      ),
                      Text(
                        ' 待确认',
                        style: TextStyle(
                          fontSize: 11,
                          color: c.textSecondary,
                        ),
                      ),
                    ],
                  ),
          ),
          const SizedBox(height: 8),
          if (metrics.avgCacheHitRate != null)
            _HubMetricRow(
              label: '缓存命中',
              valueWidget: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    formatPercent(metrics.avgCacheHitRate),
                    style: qingyaMonoStyle(
                      size: 12,
                      weight: FontWeight.w600,
                      color: c.cacheRateColor(metrics.avgCacheHitRate),
                    ),
                  ),
                  Text(
                    ' 平均',
                    style: TextStyle(fontSize: 11, color: c.textTertiary),
                  ),
                ],
              ),
            )
          else
            _HubMetricRow(
              label: '覆盖范围',
              valueWidget: Text(
                dormant
                    ? '--'
                    : '${metrics.machineCount} 设备 · ${metrics.projectCount} 项目',
                style: qingyaMonoStyle(
                  size: 11.5,
                  weight: FontWeight.w600,
                  color: dormant ? c.textTertiary : c.textPrimary,
                ),
              ),
            ),
          const SizedBox(height: 8),
          _HubMetricRow(
            label: '平均首字',
            valueWidget: Text(
              dormant ? '--' : formatTtftMs(metrics.avgTtftMs),
              style: qingyaMonoStyle(
                size: 12,
                weight: FontWeight.w700,
                color: dormant
                    ? c.textTertiary
                    : c.ttftColor(metrics.avgTtftMs),
              ),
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
  });

  final String label;
  final Widget valueWidget;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            color: c.textTertiary,
          ),
        ),
        Flexible(
          child: Align(
            alignment: Alignment.centerRight,
            child: valueWidget,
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
  });

  final SproutStage stage;
  final bool dormant;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final fg = dormant ? c.textTertiary : c.done;
    final bg = dormant ? c.surfaceSubtle : c.doneSoft;
    return Tooltip(
      message: '今日轻芽阶段：${stage.shortTag}',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            CustomPaint(
              size: const Size(11, 11),
              painter: _MiniSproutLeafPainter(color: fg),
            ),
            const SizedBox(width: 3.5),
            Text(
              dormant ? '静息' : stage.labelZh,
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w600,
                color: fg,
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
  });

  final SessionFlowTargetNode target;
  final bool highlighted;
  final bool dimmed;
  final bool pinned;
  final ValueChanged<bool> onHoverChanged;
  final VoidCallback onTap;
  final bool compact;

  Widget _buildLeadingIcon(QingyaPalette c) {
    switch (target.mode) {
      case SessionFlowTargetMode.model:
        if (target.isAgentFallback) {
          return AgentIcon(
            agent: target.agentHint,
            size: 13,
            framed: true,
            frameSize: 22,
            borderRadius: 6,
          );
        }
        return ModelIcon(
          model: target.title,
          size: 13,
          framed: true,
          frameSize: 22,
          borderRadius: 6,
        );
      case SessionFlowTargetMode.project:
        return Container(
          width: 22,
          height: 22,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: c.doneSoft,
            borderRadius: BorderRadius.circular(6),
            border: Border.all(
              color: c.done.withValues(alpha: 0.25),
              width: 0.7,
            ),
          ),
          child: Icon(Icons.folder_outlined, size: 13, color: c.done),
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
          width: 22,
          height: 22,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: fg.withValues(alpha: c.isDark ? 0.16 : 0.10),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(
              color: fg.withValues(alpha: 0.24),
              width: 0.7,
            ),
          ),
          child: Icon(icon, size: 13, color: fg),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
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
      barColor = rem < 20 ? c.confirm : (rem < 55 ? c.working : c.done);
      rightLabel = '余 ${rem.round()}%';
    } else {
      barColor = target.hasWorking
          ? c.done
          : (target.hasConfirmOnly ? c.working : c.primary);
      rightLabel = '占 ${(target.shareRatio * 100).round()}%';
    }

    final borderAccent = pinned || highlighted
        ? (target.hasWorking
            ? c.done
            : (target.hasConfirmOnly ? c.working : c.primary))
        : null;

    final leftSub = [
      if (target.totalTokens > 0) formatTokens(target.totalTokens),
      if (target.totalTps > 0) '${target.totalTps.toStringAsFixed(0)} t/s',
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
                    padding: EdgeInsets.fromLTRB(
                      compact ? 10 : 12,
                      compact ? 9 : 10,
                      compact ? 10 : 12,
                      compact ? 8 : 9,
                    ),
                    child: Column(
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
                                  fontSize: compact ? 11.8 : 12.2,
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
                        // 极细 3.5px 额度 / 占比进度条
                        ClipRRect(
                          borderRadius: BorderRadius.circular(QingyaRadius.pill),
                          child: SizedBox(
                            height: 3.5,
                            child: Stack(
                              children: [
                                Positioned.fill(
                                  child: ColoredBox(
                                    color: c.isDark
                                        ? Colors.white.withValues(alpha: 0.08)
                                        : c.surfaceSubtle,
                                  ),
                                ),
                                FractionallySizedBox(
                                  widthFactor: progressRatio.clamp(0.04, 1.0),
                                  child: ColoredBox(color: barColor),
                                ),
                              ],
                            ),
                          ),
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

class _ExpandOverflowPill extends StatelessWidget {
  const _ExpandOverflowPill({
    required this.expanded,
    required this.hiddenCount,
    required this.unit,
    required this.onTap,
  });

  final bool expanded;
  final int hiddenCount;
  final String unit;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.pill),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        child: Text(
          expanded ? '收起部分$unit' : '展开其余 $hiddenCount $unit',
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w500,
            color: c.textTertiary,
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
                    width: 15,
                    height: 2,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(2),
                      gradient: LinearGradient(
                        colors: [
                          c.done.withValues(alpha: 0.35),
                          c.done,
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
                color: c.doneSoft,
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
                      color: c.done,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(Icons.close_rounded, size: 12, color: c.done),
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
  });

  const _FlowGeometry.empty()
      : hubRect = null,
        leftPorts = const {},
        rightPorts = const {};

  final Rect? hubRect;
  final Map<String, Offset> leftPorts;
  final Map<String, Offset> rightPorts;

  bool closeTo(_FlowGeometry other) {
    if ((hubRect == null) != (other.hubRect == null)) return false;
    if (hubRect != null && other.hubRect != null) {
      if ((hubRect!.left - other.hubRect!.left).abs() > 0.6 ||
          (hubRect!.top - other.hubRect!.top).abs() > 0.6 ||
          (hubRect!.width - other.hubRect!.width).abs() > 0.6 ||
          (hubRect!.height - other.hubRect!.height).abs() > 0.6) {
        return false;
      }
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

/// 静态背景层：边缘自然消隐的精密微点阵 + 十字刻度 + 水平光学轴 + 中枢氛围柔光。
class _SessionFlowBackdropPainter extends CustomPainter {
  const _SessionFlowBackdropPainter({
    required this.palette,
    required this.geometry,
    required this.isDormant,
    required this.hasConfirm,
    required this.hasWorking,
    required this.spacious,
  });

  final QingyaPalette palette;
  final _FlowGeometry geometry;
  final bool isDormant;
  final bool hasConfirm;
  final bool hasWorking;
  final bool spacious;

  @override
  void paint(Canvas canvas, Size size) {
    final hubRect = geometry.hubRect;
    final center = hubRect?.center ?? Offset(size.width / 2, size.height / 2);

    // 1. 径向渐隐微点阵与每隔 4 格的精密十字刻度
    final step = spacious ? 24.0 : 22.0;
    final rx = math.max(200.0, size.width * 0.50);
    final ry = math.max(150.0, size.height * 0.54);
    final dotBase = palette.textTertiary;
    final maxAlpha = palette.isDark ? 0.24 : 0.21;

    final colStart = -((center.dx / step).floor());
    final colEnd = ((size.width - center.dx) / step).ceil();
    final rowStart = -((center.dy / step).floor());
    final rowEnd = ((size.height - center.dy) / step).ceil();

    final dotPaint = Paint();
    final crossPaint = Paint()
      ..strokeWidth = 0.75
      ..strokeCap = StrokeCap.round;

    final inflatedHub = hubRect?.inflate(6);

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
          crossPaint.color = dotBase.withValues(alpha: alpha * 1.15);
          const arm = 2.4;
          canvas.drawLine(Offset(x - arm, y), Offset(x + arm, y), crossPaint);
          canvas.drawLine(Offset(x, y - arm), Offset(x, y + arm), crossPaint);
        } else {
          dotPaint.color = dotBase.withValues(alpha: alpha);
          canvas.drawCircle(Offset(x, y), 1.0, dotPaint);
        }
      }
    }

    // 2. 贯穿中枢的极细水平光学基准轴
    final axisHalf = math.min(size.width * 0.46, 680.0);
    final axisRect = Rect.fromLTRB(
      center.dx - axisHalf,
      center.dy - 1,
      center.dx + axisHalf,
      center.dy + 1,
    );
    canvas.drawLine(
      Offset(center.dx - axisHalf, center.dy),
      Offset(center.dx + axisHalf, center.dy),
      Paint()
        ..shader = LinearGradient(
          colors: [
            palette.border.withValues(alpha: 0.0),
            palette.border.withValues(alpha: palette.isDark ? 0.24 : 0.22),
            palette.border.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.5, 1.0],
        ).createShader(axisRect)
        ..strokeWidth = 0.9,
    );

    // 3. 中枢背后极克制氛围光晕
    if (!isDormant) {
      final auraColor = hasWorking
          ? palette.done
          : (hasConfirm ? palette.working : palette.border);
      final auraAlpha = hasWorking
          ? (palette.isDark ? 0.14 : 0.085)
          : (hasConfirm
              ? (palette.isDark ? 0.12 : 0.075)
              : (palette.isDark ? 0.05 : 0.03));
      final auraRadius = spacious ? 250.0 : 190.0;
      canvas.drawCircle(
        center,
        auraRadius,
        Paint()
          ..shader = RadialGradient(
            colors: [
              auraColor.withValues(alpha: auraAlpha),
              auraColor.withValues(alpha: auraAlpha * 0.28),
              auraColor.withValues(alpha: 0.0),
            ],
            stops: const [0.0, 0.46, 1.0],
          ).createShader(Rect.fromCircle(center: center, radius: auraRadius)),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _SessionFlowBackdropPainter oldDelegate) {
    return oldDelegate.palette != palette ||
        !oldDelegate.geometry.closeTo(geometry) ||
        oldDelegate.isDormant != isDormant ||
        oldDelegate.hasConfirm != hasConfirm ||
        oldDelegate.hasWorking != hasWorking ||
        oldDelegate.spacious != spacious;
  }
}

/// 动态光学贝塞尔曲线层：工作中翠绿流光脉冲 + 待确认琥珀虚线游走 + 已完成柔灰纤丝。
class _SessionFlowCurvesPainter extends CustomPainter {
  const _SessionFlowCurvesPainter({
    required this.palette,
    required this.geometry,
    required this.leftNodes,
    required this.rightTargets,
    required this.focusLeftIds,
    required this.focusRightIds,
    required this.hasSpotlight,
    required this.progress,
    required this.spacious,
  });

  final QingyaPalette palette;
  final _FlowGeometry geometry;
  final List<SessionFlowLeftNode> leftNodes;
  final List<SessionFlowTargetNode> rightTargets;
  final Set<String> focusLeftIds;
  final Set<String> focusRightIds;
  final bool hasSpotlight;
  final double progress;
  final bool spacious;

  Path _buildBezier(Offset a, Offset b) {
    final dx = (b.dx - a.dx).abs();
    final c1 = Offset(a.dx + dx * 0.48, a.dy);
    final c2 = Offset(b.dx - dx * 0.48, b.dy);
    return Path()
      ..moveTo(a.dx, a.dy)
      ..cubicTo(c1.dx, c1.dy, c2.dx, c2.dy, b.dx, b.dy);
  }

  /// 沿贝塞尔曲线绘制向前游走的虚线（用于待确认会话）。
  void _drawAnimatedDashedPath(
    Canvas canvas,
    Path path,
    Color color, {
    required double strokeWidth,
    required double alpha,
    double dashLen = 5.5,
    double gapLen = 5.5,
  }) {
    final paint = Paint()
      ..color = color.withValues(alpha: alpha)
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;

    final step = dashLen + gapLen;
    final shift = (progress * 4.0 % 1.0) * step;

    for (final metric in path.computeMetrics()) {
      final total = metric.length;
      if (total <= 1) continue;
      var dist = -step + shift;
      while (dist < total) {
        final start = dist.clamp(0.0, total);
        final end = (dist + dashLen).clamp(0.0, total);
        if (end > start + 0.5) {
          canvas.drawPath(metric.extractPath(start, end), paint);
        }
        dist += step;
      }
    }
  }

  /// 沿贝塞尔曲线绘制翠绿底轨 + 发光流光彗尾（用于工作中实时流）。
  void _drawFlowingStreamPath(
    Canvas canvas,
    Path path,
    Color baseColor,
    Color brightColor, {
    required double phase,
    required double speedScale,
    required bool highlighted,
    required bool dimmed,
  }) {
    final baseAlpha = dimmed
        ? 0.09
        : (highlighted
            ? (palette.isDark ? 0.58 : 0.52)
            : (palette.isDark ? 0.28 : 0.25));
    canvas.drawPath(
      path,
      Paint()
        ..color = baseColor.withValues(alpha: baseAlpha)
        ..style = PaintingStyle.stroke
        ..strokeWidth = highlighted ? 1.9 : 1.35
        ..strokeCap = StrokeCap.round,
    );

    if (dimmed) return;

    for (final metric in path.computeMetrics()) {
      final total = metric.length;
      if (total < 16) continue;
      final segLen = (total * 0.24).clamp(22.0, 52.0);
      final t = (progress * speedScale + phase) % 1.0;
      final head = t * (total + segLen);
      final tail = (head - segLen).clamp(0.0, total);
      final clampedHead = head.clamp(0.0, total);
      if (clampedHead <= tail + 1.0) continue;

      final segPath = metric.extractPath(tail, clampedHead);
      // 柔光外晕
      canvas.drawPath(
        segPath,
        Paint()
          ..color = brightColor.withValues(alpha: palette.isDark ? 0.26 : 0.18)
          ..style = PaintingStyle.stroke
          ..strokeWidth = highlighted ? 6.2 : 5.0
          ..strokeCap = StrokeCap.round,
      );
      // 清晰发光主核
      canvas.drawPath(
        segPath,
        Paint()
          ..color = brightColor.withValues(alpha: highlighted ? 0.96 : 0.88)
          ..style = PaintingStyle.stroke
          ..strokeWidth = highlighted ? 2.3 : 1.85
          ..strokeCap = StrokeCap.round,
      );
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    final hubRect = geometry.hubRect;
    if (hubRect == null) return;
    final hubLeft = Offset(hubRect.left, hubRect.center.dy);
    final hubRight = Offset(hubRect.right, hubRect.center.dy);

    final brightDone = palette.isDark
        ? Color.lerp(palette.done, const Color(0xFF7DF7CB), 0.36)!
        : palette.done;
    final mutedTrack = palette.isDark
        ? Colors.white.withValues(alpha: 0.14)
        : palette.border.withValues(alpha: 0.65);

    // 左栏会话 → 中枢左插座
    for (var i = 0; i < leftNodes.length; i++) {
      final node = leftNodes[i];
      final port = geometry.leftPorts[node.id];
      if (port == null) continue;
      final path = _buildBezier(port, hubLeft);
      final hi = focusLeftIds.contains(node.id);
      final dim = hasSpotlight && !hi;

      if (node.isConfirm) {
        _drawAnimatedDashedPath(
          canvas,
          path,
          palette.working,
          strokeWidth: hi ? 2.0 : 1.45,
          alpha: dim ? 0.14 : (hi ? 0.95 : 0.72),
        );
      } else if (node.isWorking) {
        final speedScale = node.tps != null && node.tps! > 0
            ? (0.9 + (node.tps! / 160.0)).clamp(0.85, 1.5)
            : 1.0;
        _drawFlowingStreamPath(
          canvas,
          path,
          palette.done,
          brightDone,
          phase: i * 0.27,
          speedScale: speedScale,
          highlighted: hi,
          dimmed: dim,
        );
      } else {
        canvas.drawPath(
          path,
          Paint()
            ..color = mutedTrack.withValues(
              alpha: dim ? 0.08 : (hi ? 0.75 : (palette.isDark ? 0.18 : 0.45)),
            )
            ..style = PaintingStyle.stroke
            ..strokeWidth = hi ? 1.65 : 1.15
            ..strokeCap = StrokeCap.round,
        );
      }
    }

    // 中枢右插座 → 右栏去向节点
    for (var i = 0; i < rightTargets.length; i++) {
      final target = rightTargets[i];
      final port = geometry.rightPorts[target.id];
      if (port == null) continue;
      final path = _buildBezier(hubRight, port);
      final hi = focusRightIds.contains(target.id);
      final dim = hasSpotlight && !hi;

      if (target.hasWorking) {
        final speedScale = target.totalTps > 0
            ? (0.95 + (target.totalTps / 180.0)).clamp(0.9, 1.5)
            : 1.0;
        _drawFlowingStreamPath(
          canvas,
          path,
          palette.done,
          brightDone,
          phase: 0.16 + i * 0.23,
          speedScale: speedScale,
          highlighted: hi,
          dimmed: dim,
        );
      } else if (target.hasConfirmOnly) {
        _drawAnimatedDashedPath(
          canvas,
          path,
          palette.working,
          strokeWidth: hi ? 1.9 : 1.4,
          alpha: dim ? 0.14 : (hi ? 0.90 : 0.65),
        );
      } else {
        canvas.drawPath(
          path,
          Paint()
            ..color = mutedTrack.withValues(
              alpha: dim ? 0.08 : (hi ? 0.72 : (palette.isDark ? 0.16 : 0.42)),
            )
            ..style = PaintingStyle.stroke
            ..strokeWidth = hi ? 1.6 : 1.15
            ..strokeCap = StrokeCap.round,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _SessionFlowCurvesPainter oldDelegate) {
    return oldDelegate.progress != progress ||
        oldDelegate.palette != palette ||
        !oldDelegate.geometry.closeTo(geometry) ||
        oldDelegate.hasSpotlight != hasSpotlight ||
        !setEquals(oldDelegate.focusLeftIds, focusLeftIds) ||
        !setEquals(oldDelegate.focusRightIds, focusRightIds) ||
        !identical(oldDelegate.leftNodes, leftNodes) ||
        !identical(oldDelegate.rightTargets, rightTargets);
  }
}

/// 前景端口层：在中枢左右边缘与卡片边缘绘制同心端口环，确保与曲线严丝合缝。
class _SessionFlowPortsPainter extends CustomPainter {
  const _SessionFlowPortsPainter({
    required this.palette,
    required this.geometry,
    required this.leftNodes,
    required this.rightTargets,
    required this.focusLeftIds,
    required this.focusRightIds,
    required this.hasSpotlight,
    required this.isDormant,
  });

  final QingyaPalette palette;
  final _FlowGeometry geometry;
  final List<SessionFlowLeftNode> leftNodes;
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
    double alpha = 1.0,
  }) {
    if (glowing) {
      canvas.drawCircle(
        center,
        radius + 3.2,
        Paint()..color = ringColor.withValues(alpha: (palette.isDark ? 0.28 : 0.18) * alpha),
      );
    }
    canvas.drawCircle(
      center,
      radius,
      Paint()..color = palette.scaffold,
    );
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..color = ringColor.withValues(alpha: alpha)
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth,
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    final hubRect = geometry.hubRect;
    if (hubRect == null) return;

    // 1. 中枢左右同心主插座环
    final hasAnyWorking = leftNodes.any((n) => n.isWorking);
    final hasAnyConfirm = leftNodes.any((n) => n.isConfirm);
    final hubSocketColor = isDormant
        ? palette.textTertiary
        : (hasAnyWorking
            ? palette.done
            : (hasAnyConfirm ? palette.working : palette.border));
    _drawPortRing(
      canvas,
      Offset(hubRect.left, hubRect.center.dy),
      hubSocketColor,
      radius: 4.8,
      strokeWidth: 1.7,
      glowing: !isDormant && (hasAnyWorking || hasAnyConfirm),
    );
    _drawPortRing(
      canvas,
      Offset(hubRect.right, hubRect.center.dy),
      hubSocketColor,
      radius: 4.8,
      strokeWidth: 1.7,
      glowing: !isDormant && (hasAnyWorking || hasAnyConfirm),
    );

    // 2. 左栏会话右边缘端口环
    for (final node in leftNodes) {
      final port = geometry.leftPorts[node.id];
      if (port == null) continue;
      final hi = focusLeftIds.contains(node.id);
      final dim = hasSpotlight && !hi;
      final col = node.isConfirm
          ? palette.working
          : (node.isWorking ? palette.done : palette.border);
      _drawPortRing(
        canvas,
        port,
        col,
        radius: hi ? 3.8 : 3.3,
        strokeWidth: 1.4,
        glowing: !dim && (node.isLive || hi),
        alpha: dim ? 0.25 : 1.0,
      );
    }

    // 3. 右栏去向左边缘端口环
    for (final target in rightTargets) {
      final port = geometry.rightPorts[target.id];
      if (port == null) continue;
      final hi = focusRightIds.contains(target.id);
      final dim = hasSpotlight && !hi;
      final col = target.hasWorking
          ? palette.done
          : (target.hasConfirmOnly ? palette.working : palette.border);
      _drawPortRing(
        canvas,
        port,
        col,
        radius: hi ? 3.8 : 3.3,
        strokeWidth: 1.4,
        glowing: !dim && (target.hasWorking || target.hasConfirmOnly || hi),
        alpha: dim ? 0.25 : 1.0,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _SessionFlowPortsPainter oldDelegate) {
    return oldDelegate.palette != palette ||
        !oldDelegate.geometry.closeTo(geometry) ||
        oldDelegate.hasSpotlight != hasSpotlight ||
        !setEquals(oldDelegate.focusLeftIds, focusLeftIds) ||
        !setEquals(oldDelegate.focusRightIds, focusRightIds) ||
        oldDelegate.isDormant != isDormant ||
        !identical(oldDelegate.leftNodes, leftNodes) ||
        !identical(oldDelegate.rightTargets, rightTargets);
  }
}
