import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:motor/motor.dart';

import '../../data/desktop/desktop_platform.dart';
import '../../data/desktop/island_controller.dart';
import '../../data/desktop/island_models.dart';
import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../domain/sprout_growth.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../widgets/common/agent_icon.dart';
import '../widgets/common/brand_mark.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/qingya_sprout.dart';

const _islandBg = Color(0xF50B0C0F);
const _islandElevated = Color(0xFF15171D);
const _islandHighlight = Color(0xFF1E222B);
const _islandDivider = Color(0x14FFFFFF);
const _islandFg = Color(0xFFF3F4F6);
const _islandSecondary = Color(0xFFB4BAC8);
const _islandMuted = Color(0xFF7B8292);

/// 主窗不再内嵌 Overlay。
class DesktopIslandOverlay extends ConsumerWidget {
  const DesktopIslandOverlay({
    super.key,
    required this.onOpenSession,
  });

  final void Function(Session session) onOpenSession;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return const SizedBox.shrink();
  }
}

/// Windows 屏顶灵动岛主画布：
/// 1. 自动收起极简细条（10px 高度，几乎不占据屏幕，仅保留柔和状态光点）
/// 2. 悬停胶囊态（清晰分区展示在线设备、当前状态、今日用量与费用）
/// 3. 通知播报卡片（分层摘要 + 底部自动收起倒计时细线）
/// 4. 展开指挥面板（分段筛选槽 + 左侧状态竖条会话卡 + 一键打开主窗口）
class IslandSurface extends StatefulWidget {
  const IslandSurface({
    super.key,
    required this.viewModel,
    required this.onOpenSession,
    this.onOpenMain,
    this.onHoverEnter,
    this.onHoverExit,
    this.onTap,
    this.onCollapse,
    this.onCloseIsland,
    this.onAnnouncementFinished,
    this.fillHost = false,
    this.standalone = false,
  });

  final IslandViewModel viewModel;
  final void Function(Session session) onOpenSession;
  final VoidCallback? onOpenMain;
  final VoidCallback? onHoverEnter;
  final VoidCallback? onHoverExit;
  final VoidCallback? onTap;
  final VoidCallback? onCollapse;
  final VoidCallback? onCloseIsland;
  final VoidCallback? onAnnouncementFinished;
  final bool fillHost;
  final bool standalone;

  @override
  State<IslandSurface> createState() => _IslandSurfaceState();
}

class _IslandSurfaceState extends State<IslandSurface>
    with SingleTickerProviderStateMixin {
  late final AnimationController _enter;
  late IslandPhase _lastPhase;

  @override
  void initState() {
    super.initState();
    _lastPhase = widget.viewModel.phase;
    _enter = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
    );
    if (!widget.standalone) {
      _enter.value = 1;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (widget.standalone && _enter.value < 1 && !_enter.isAnimating) {
      if (QingyaMotion.isReduced(context)) {
        _enter.value = 1;
      } else {
        unawaited(_enter.forward(from: 0));
      }
    }
  }

  @override
  void didUpdateWidget(covariant IslandSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.viewModel.phase != widget.viewModel.phase) {
      _lastPhase = oldWidget.viewModel.phase;
    }
    if (widget.standalone &&
        !oldWidget.standalone &&
        widget.viewModel.isVisible) {
      if (QingyaMotion.isReduced(context)) {
        _enter.value = 1;
      } else {
        unawaited(_enter.forward(from: 0));
      }
    }
  }

  @override
  void dispose() {
    _enter.dispose();
    super.dispose();
  }

  bool _isExpanding(IslandPhase from, IslandPhase to) {
    int rank(IslandPhase p) => switch (p) {
          IslandPhase.hidden => 0,
          IslandPhase.strip => 1,
          IslandPhase.hover => 2,
          IslandPhase.card => 3,
        };
    return rank(to) > rank(from);
  }

  Duration _morphDuration(IslandPhase from, IslandPhase to) {
    final expanding = _isExpanding(from, to);
    if (to == IslandPhase.card || from == IslandPhase.card) {
      return Duration(
        milliseconds: expanding ? kIslandCardExpandMs : kIslandCardCollapseMs,
      );
    }
    return Duration(
      milliseconds: expanding ? kIslandExpandMs : kIslandCollapseMs,
    );
  }

  (double, double) _visualSize(IslandViewModel vm) {
    return switch (vm.phase) {
      IslandPhase.hidden => (kIslandStripWidth, kIslandStripHeight),
      IslandPhase.strip => (kIslandStripWidth, kIslandStripHeight),
      IslandPhase.hover => (kIslandHoverWidth, kIslandHoverHeight),
      IslandPhase.card => vm.hasAnnouncement
          ? (kIslandAnnounceWidth, kIslandAnnounceHeight)
          : (
              kIslandCardWidth,
              vm.hasSessions ? kIslandCardHeightList : kIslandCardHeightEmpty,
            ),
    };
  }

  Motion _morphMotion(IslandPhase from, IslandPhase to) {
    final expanding = _isExpanding(from, to);
    final duration = _morphDuration(from, to);
    return expanding
        ? CupertinoMotion.smooth(duration: duration, snapToEnd: true)
        : CupertinoMotion.snappy(duration: duration, snapToEnd: true);
  }

  @override
  Widget build(BuildContext context) {
    final viewModel = widget.viewModel;
    if (!viewModel.isVisible) return const SizedBox.shrink();

    final size = _visualSize(viewModel);
    final disableAnim = QingyaMotion.isReduced(context);
    final morphMotion = _morphMotion(_lastPhase, viewModel.phase);

    return Align(
      alignment: Alignment.topCenter,
      child: FadeTransition(
        opacity: CurvedAnimation(parent: _enter, curve: Curves.easeOut),
        child: MouseRegion(
          opaque: false,
          onEnter: (_) => widget.onHoverEnter?.call(),
          onExit: (_) => widget.onHoverExit?.call(),
          child: GestureDetector(
            behavior: HitTestBehavior.deferToChild,
            onTap: widget.onTap,
            child: MotionBuilder<Size>(
              motion: morphMotion,
              value: Size(size.$1, size.$2),
              converter: const SizeMotionConverter(),
              active: !disableAnim,
              child: QingyaFadeThroughSwitcher(
                duration: QingyaMotion.fast,
                alignment: Alignment.topCenter,
                child: KeyedSubtree(
                  key: ValueKey(
                    '${viewModel.phase.name}_'
                    '${viewModel.hasAnnouncement}_'
                    '${viewModel.pinned}',
                  ),
                  child: _IslandBody(
                    viewModel: viewModel,
                    fillHost: widget.fillHost,
                    onOpenSession: widget.onOpenSession,
                    onOpenMain: widget.onOpenMain,
                    onCollapse: widget.onCollapse,
                    onCloseIsland: widget.onCloseIsland,
                    onAnnouncementFinished: widget.onAnnouncementFinished,
                  ),
                ),
              ),
              builder: (context, animatedSize, child) {
                return Container(
                  width: widget.fillHost
                      ? double.infinity
                      : math.max(kIslandStripWidth, animatedSize.width),
                  height: math.max(kIslandStripHeight, animatedSize.height),
                  alignment: Alignment.topCenter,
                  clipBehavior: Clip.none,
                  child: child,
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class IslandSurfaceConnected extends ConsumerWidget {
  const IslandSurfaceConnected({
    super.key,
    required this.onOpenSession,
    this.onOpenMain,
  });

  final void Function(Session session) onOpenSession;
  final VoidCallback? onOpenMain;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!isQingyaDesktop) return const SizedBox.shrink();
    final vm = ref.watch(islandControllerProvider);
    final ctrl = ref.read(islandControllerProvider.notifier);
    return IslandSurface(
      viewModel: vm,
      onOpenSession: onOpenSession,
      onOpenMain: onOpenMain,
      onHoverEnter: ctrl.onHoverEnter,
      onHoverExit: ctrl.onHoverExit,
      onTap: ctrl.onTap,
      onCollapse: ctrl.collapse,
      onCloseIsland: () => unawaited(ctrl.setIslandEnabled(false)),
      onAnnouncementFinished: ctrl.onAnnouncementFinished,
    );
  }
}

class _IslandBody extends StatelessWidget {
  const _IslandBody({
    required this.viewModel,
    required this.onOpenSession,
    this.onOpenMain,
    this.onCollapse,
    this.onCloseIsland,
    this.onAnnouncementFinished,
    this.fillHost = false,
  });

  final IslandViewModel viewModel;
  final void Function(Session session) onOpenSession;
  final VoidCallback? onOpenMain;
  final VoidCallback? onCollapse;
  final VoidCallback? onCloseIsland;
  final VoidCallback? onAnnouncementFinished;
  final bool fillHost;

  Color _stateColor(QingyaPalette c, SessionState? state) => switch (state) {
        SessionState.confirm => c.confirm,
        SessionState.working => c.working,
        SessionState.done => c.done,
        _ => _islandMuted,
      };

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final phase = viewModel.phase;
    final accent = _stateColor(
      c,
      viewModel.announcement?.state ?? viewModel.primary?.state,
    );

    if (phase == IslandPhase.strip) {
      return _SlimIslandStrip(
        viewModel: viewModel,
        accent: accent,
        fillHost: fillHost,
      );
    }

    if (phase == IslandPhase.hover) {
      return _HoverCapsule(
        viewModel: viewModel,
        accent: accent,
        fillHost: fillHost,
        onCloseIsland: onCloseIsland,
      );
    }

    if (viewModel.hasAnnouncement) {
      return _AnnouncementCard(
        announcement: viewModel.announcement!,
        accent: accent,
        fillHost: fillHost,
        onFinished: onAnnouncementFinished,
      );
    }

    return _CommandPanel(
      viewModel: viewModel,
      accent: accent,
      fillHost: fillHost,
      onOpenSession: onOpenSession,
      onOpenMain: onOpenMain,
      onCollapse: onCollapse,
      onCloseIsland: onCloseIsland,
    );
  }
}

/// 极简贴顶细条：10px 高度，不显示杂乱角标，仅以克制光轨与状态微点呈现实时脉动。
class _SlimIslandStrip extends StatelessWidget {
  const _SlimIslandStrip({
    required this.viewModel,
    required this.accent,
    this.fillHost = false,
  });

  final IslandViewModel viewModel;
  final Color accent;
  final bool fillHost;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final confirm = viewModel.confirmCount;
    final working = viewModel.workingCount;
    final done = viewModel.doneCount;
    final hasActive = confirm + working + done > 0;
    final shouldPulseDot = viewModel.connected && (confirm > 0 || working > 0);
    // 细条态仅在「待确认」紧急状态下脉冲外壳描边，日常工作态由节流微点提示，避免透明窗满帧重绘阴影。
    final shouldPulseShell = viewModel.connected && confirm > 0;

    final activeDots = <Color>[
      if (confirm > 0) c.confirm,
      if (working > 0) c.working,
      if (done > 0) c.done,
    ];

    return _ObsidianShell(
      accent: viewModel.connected && hasActive ? accent : null,
      pulse: shouldPulseShell,
      compactShadow: true,
      borderRadius: BorderRadius.circular(999),
      child: Container(
        width: fillHost ? double.infinity : kIslandStripWidth,
        height: kIslandStripHeight,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(999),
          gradient: viewModel.connected && hasActive
              ? LinearGradient(
                  begin: Alignment.centerLeft,
                  end: Alignment.centerRight,
                  colors: [
                    _islandBg,
                    Color.lerp(_islandBg, accent, 0.24)!,
                    _islandBg,
                  ],
                )
              : const LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Color(0xF7191C24),
                    Color(0xF70B0C10),
                  ],
                ),
        ),
        child: Center(
          child: !viewModel.connected
              ? Container(
                  width: 22,
                  height: 2.5,
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(999),
                  ),
                )
              : !hasActive
                  ? Container(
                      width: 28,
                      height: 2.5,
                      decoration: BoxDecoration(
                        gradient: viewModel.sproutEnabled &&
                                viewModel.sproutGrowth.stage != SproutStage.seed
                            ? LinearGradient(
                                colors: viewModel.sproutGrowth.stage ==
                                        SproutStage.bloom
                                    ? const [
                                        Color(0x8822D399),
                                        Color(0xCCFDE68A),
                                        Color(0x8822D399),
                                      ]
                                    : [
                                        const Color(0xFF22D399)
                                            .withValues(alpha: 0.35),
                                        const Color(0xFF4AE4A2)
                                            .withValues(alpha: 0.80),
                                        const Color(0xFF22D399)
                                            .withValues(alpha: 0.35),
                                      ],
                              )
                            : null,
                        color: viewModel.sproutEnabled &&
                                viewModel.sproutGrowth.stage != SproutStage.seed
                            ? null
                            : Colors.white.withValues(alpha: 0.30),
                        borderRadius: BorderRadius.circular(999),
                      ),
                    )
                  : Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (var i = 0; i < activeDots.length; i++) ...[
                          if (i > 0) const SizedBox(width: 4),
                          if (i == 0 && shouldPulseDot)
                            _BreathingMicroDot(color: activeDots[i])
                          else
                            Container(
                              width: 4.5,
                              height: 4.5,
                              decoration: BoxDecoration(
                                color: activeDots[i],
                                shape: BoxShape.circle,
                              ),
                            ),
                        ],
                        const SizedBox(width: 6),
                        Container(
                          width: 20,
                          height: 2.5,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(999),
                            gradient: LinearGradient(
                              colors: [
                                accent.withValues(alpha: 0.85),
                                accent.withValues(alpha: 0.25),
                              ],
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

/// 悬停胶囊态：分区展示在线设备、核心状态、今日消耗与估算费用，克制清晰。
class _HoverCapsule extends StatelessWidget {
  const _HoverCapsule({
    required this.viewModel,
    required this.accent,
    this.fillHost = false,
    this.onCloseIsland,
  });

  final IslandViewModel viewModel;
  final Color accent;
  final bool fillHost;
  final VoidCallback? onCloseIsland;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final costText = viewModel.todayCostUsd == null
        ? null
        : formatUsd(viewModel.todayCostUsd);
    final tokensText = IslandViewModel.formatLiveTokens(viewModel.todayTokens);

    final (Color statusColor, String statusText, bool pulseDot) =
        viewModel.confirmCount > 0
            ? (c.confirm, '${viewModel.confirmCount} 待确认', true)
            : viewModel.workingSessions > 0
                ? (c.working, '${viewModel.workingSessions} 进行中', true)
                : viewModel.doneCount > 0
                    ? (c.done, '${viewModel.doneCount} 已完成', false)
                    : (_islandMuted, '空闲', false);

    return _ObsidianShell(
      accent: viewModel.confirmCount > 0 ? c.confirm : null,
      pulse: viewModel.confirmCount > 0,
      borderRadius: BorderRadius.circular(999),
      child: Container(
        width: fillHost ? double.infinity : kIslandHoverWidth,
        height: kIslandHoverHeight,
        padding: EdgeInsets.fromLTRB(9, 0, onCloseIsland != null ? 8 : 11, 0),
        decoration: _obsidianFill(BorderRadius.circular(999)),
        child: Row(
          children: [
            if (viewModel.sproutEnabled)
              QingyaSproutBadge(
                growth: viewModel.sproutGrowth,
                size: 24,
                dotColor: viewModel.connected ? c.online : c.offline,
              )
            else
              _BrandEmblem(
                size: 24,
                dotColor: viewModel.connected ? c.online : c.offline,
              ),
            const SizedBox(width: 9),
            if (!viewModel.connected)
              const Expanded(
                child: Text(
                  '轻芽 · 服务未连接',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: _islandMuted,
                  ),
                ),
              )
            else ...[
              Text(
                '${viewModel.onlineMachines} 在线',
                style: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w500,
                  color: _islandSecondary,
                  fontFeatures: kTabularFigures,
                ),
              ),
              const _HairlineSep(),
              if (pulseDot)
                _BreathingMicroDot(color: statusColor, size: 6)
              else
                Container(
                  width: 5.5,
                  height: 5.5,
                  decoration: BoxDecoration(
                    color: statusColor,
                    shape: BoxShape.circle,
                  ),
                ),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  statusText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: statusColor == _islandMuted ? _islandMuted : _islandFg,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              const _HairlineSep(),
              Text(
                tokensText,
                style: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: _islandFg,
                  fontFeatures: kTabularFigures,
                ),
              ),
              if (costText != null) ...[
                const SizedBox(width: 6),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: _islandElevated,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: _islandDivider, width: 0.7),
                  ),
                  child: Text(
                    costText,
                    style: const TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: _islandSecondary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ),
              ],
            ],
            const SizedBox(width: 5),
            const Icon(
              Icons.keyboard_arrow_down_rounded,
              size: 15,
              color: _islandMuted,
            ),
            if (onCloseIsland != null) ...[
              const SizedBox(width: 2),
              Tooltip(
                message: '关闭灵动岛',
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onCloseIsland,
                  child: Material(
                    color: Colors.transparent,
                    shape: const CircleBorder(),
                    child: InkWell(
                      key: const Key('island-hover-close-button'),
                      customBorder: const CircleBorder(),
                      hoverColor: _islandHighlight,
                      onTap: onCloseIsland,
                      child: const SizedBox(
                        width: 22,
                        height: 22,
                        child: Icon(
                          Icons.close_rounded,
                          size: 13.5,
                          color: _islandMuted,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 通知播报卡片：清晰分层信息 + 底部倒计时细线，自动收起时视觉预期明确。
class _AnnouncementCard extends StatefulWidget {
  const _AnnouncementCard({
    required this.announcement,
    required this.accent,
    this.fillHost = false,
    this.onFinished,
  });

  final IslandAnnouncement announcement;
  final Color accent;
  final bool fillHost;
  final VoidCallback? onFinished;

  @override
  State<_AnnouncementCard> createState() => _AnnouncementCardState();
}

class _AnnouncementCardState extends State<_AnnouncementCard>
    with TickerProviderStateMixin {
  late final AnimationController _marquee;
  late final AnimationController _countdown;
  final _textKey = GlobalKey();
  double _textWidth = 0;
  double _viewWidth = 0;
  bool _needsMarquee = false;
  bool _finished = false;
  Timer? _finishTimer;

  @override
  void initState() {
    super.initState();
    _marquee = AnimationController(vsync: this);
    _countdown = AnimationController(
      vsync: this,
      duration: const Duration(seconds: kIslandAnnounceSeconds),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => _measureAndRun());
  }

  @override
  void didUpdateWidget(covariant _AnnouncementCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.announcement.line != widget.announcement.line) {
      _finished = false;
      WidgetsBinding.instance.addPostFrameCallback((_) => _measureAndRun());
    }
  }

  void _measureAndRun() {
    final box = _textKey.currentContext?.findRenderObject() as RenderBox?;
    if (!mounted) return;
    _textWidth = box?.size.width ?? 0;
    _viewWidth = (widget.fillHost
            ? math.min(MediaQuery.sizeOf(context).width, kIslandAnnounceWidth)
            : kIslandAnnounceWidth) -
        84;
    final overflow = (_textWidth - _viewWidth).clamp(0.0, 4000.0);
    _needsMarquee = overflow > 1;
    setState(() {});

    _finishTimer?.cancel();
    _marquee.stop();
    _countdown.stop();
    const totalMs = kIslandAnnounceSeconds * 1000;
    final disableAnim = QingyaMotion.isReduced(context);
    _countdown.duration = const Duration(milliseconds: totalMs);
    if (disableAnim) {
      _countdown.value = 0;
      _marquee.value = 0;
    } else {
      unawaited(_countdown.forward(from: 0));
    }
    _finishTimer = Timer(const Duration(milliseconds: totalMs), () {
      if (_finished || !mounted) return;
      _finished = true;
      widget.onFinished?.call();
    });
    if (_needsMarquee && !disableAnim) {
      _marquee.duration = const Duration(milliseconds: totalMs);
      unawaited(_marquee.forward(from: 0));
    }
  }

  @override
  void dispose() {
    _finishTimer?.cancel();
    _marquee.dispose();
    _countdown.dispose();
    super.dispose();
  }

  IconData _stateIcon(SessionState st) => switch (st) {
        SessionState.confirm => Icons.priority_high_rounded,
        SessionState.working => Icons.bolt_rounded,
        SessionState.done => Icons.check_rounded,
        SessionState.idle => Icons.circle_outlined,
      };

  @override
  Widget build(BuildContext context) {
    final a = widget.announcement;
    final radius = BorderRadius.circular(18);

    return _ObsidianShell(
      accent: widget.accent,
      pulse: true,
      borderRadius: radius,
      child: Container(
        width: widget.fillHost ? double.infinity : kIslandAnnounceWidth,
        height: kIslandAnnounceHeight,
        decoration: _obsidianFill(radius),
        child: Stack(
          children: [
            Positioned.fill(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 2),
                child: Row(
                  children: [
                    Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Container(
                          width: 30,
                          height: 30,
                          decoration: BoxDecoration(
                            color: widget.accent.withValues(alpha: 0.16),
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: widget.accent.withValues(alpha: 0.38),
                              width: 0.9,
                            ),
                          ),
                          alignment: Alignment.center,
                          child: a.agentSlug.isNotEmpty
                              ? AgentIcon(
                                  agent: a.agentSlug,
                                  size: 16,
                                  monochromeColor: _islandFg,
                                )
                              : Icon(
                                  _stateIcon(a.state),
                                  size: 16,
                                  color: widget.accent,
                                ),
                        ),
                        if (a.agentSlug.isNotEmpty)
                          Positioned(
                            right: -2,
                            bottom: -2,
                            child: Container(
                              width: 12,
                              height: 12,
                              decoration: BoxDecoration(
                                color: widget.accent,
                                shape: BoxShape.circle,
                                border:
                                    Border.all(color: _islandBg, width: 1.4),
                              ),
                              child: Icon(
                                _stateIcon(a.state),
                                size: 7.5,
                                color: _islandBg,
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Text(
                                a.state.labelZh,
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: widget.accent,
                                  height: 1.15,
                                ),
                              ),
                              const Padding(
                                padding: EdgeInsets.symmetric(horizontal: 5),
                                child: Text(
                                  '·',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: _islandMuted,
                                  ),
                                ),
                              ),
                              Flexible(
                                child: Text(
                                  '${a.projectLabel}  ${a.machineName} · ${a.agentLabel}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    color: _islandFg,
                                    height: 1.15,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 3),
                          ClipRect(
                            child: SizedBox(
                              height: 16,
                              child: AnimatedBuilder(
                                animation: _marquee,
                                builder: (context, child) {
                                  if (!_needsMarquee) return child!;
                                  final overflow = (_textWidth - _viewWidth)
                                      .clamp(0.0, 4000.0);
                                  return Transform.translate(
                                    offset: Offset(-overflow * _marquee.value, 0),
                                    child: child,
                                  );
                                },
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  widthFactor: 1,
                                  child: Text(
                                    a.prompt,
                                    key: _textKey,
                                    maxLines: 1,
                                    softWrap: false,
                                    overflow: _needsMarquee
                                        ? TextOverflow.visible
                                        : TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 11,
                                      color: _islandSecondary,
                                      height: 1.2,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    const Icon(
                      Icons.close_rounded,
                      size: 14,
                      color: _islandMuted,
                    ),
                  ],
                ),
              ),
            ),
            // 底部自动收起进度细线
            Positioned(
              left: 14,
              right: 14,
              bottom: 0,
              height: 2,
              child: AnimatedBuilder(
                animation: _countdown,
                builder: (_, __) {
                  final remain = (1.0 - _countdown.value).clamp(0.0, 1.0);
                  return Align(
                    alignment: Alignment.centerLeft,
                    child: FractionallySizedBox(
                      widthFactor: remain,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: widget.accent.withValues(alpha: 0.72),
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 展开指挥面板：精简顶栏 + 凹槽分段筛选 + 左侧色标会话列表。
class _CommandPanel extends StatefulWidget {
  const _CommandPanel({
    required this.viewModel,
    required this.accent,
    required this.onOpenSession,
    this.onOpenMain,
    this.onCollapse,
    this.onCloseIsland,
    this.fillHost = false,
  });

  final IslandViewModel viewModel;
  final Color accent;
  final void Function(Session session) onOpenSession;
  final VoidCallback? onOpenMain;
  final VoidCallback? onCollapse;
  final VoidCallback? onCloseIsland;
  final bool fillHost;

  @override
  State<_CommandPanel> createState() => _CommandPanelState();
}

class _CommandPanelState extends State<_CommandPanel> {
  SessionState? _filter; // null = 全部

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final vm = widget.viewModel;
    final all = vm.sessions;
    final visible = _filter == null
        ? all
        : all.where((s) => s.state == _filter).toList();
    final height = all.isEmpty ? kIslandCardHeightEmpty : kIslandCardHeightList;

    final todayTokensText = IslandViewModel.formatLiveTokens(vm.todayTokens);
    final costText =
        vm.todayCostUsd == null ? null : formatUsd(vm.todayCostUsd);
    final growth = vm.sproutGrowth;
    final Color stageAccent = switch (growth.mood) {
      SproutMood.confirm => c.confirm,
      SproutMood.offline => _islandMuted,
      _ => growth.stage == SproutStage.bloom
          ? const Color(0xFFFDE68A)
          : const Color(0xFF4AE4A2),
    };
    final radius = BorderRadius.circular(18);

    return _ObsidianShell(
      accent: vm.confirmCount > 0 ? c.confirm : null,
      pulse: false,
      borderRadius: radius,
      child: Container(
        width: widget.fillHost ? double.infinity : kIslandCardWidth,
        height: height,
        decoration: _obsidianFill(radius),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 顶栏
            Padding(
              padding: const EdgeInsets.fromLTRB(13, 11, 10, 9),
              child: Row(
                children: [
                  if (vm.sproutEnabled)
                    _OptionalOverlayTooltip(
                      message:
                          '${growth.hintText}\n${growth.stage.descriptionZh}',
                      child: QingyaSproutBadge(
                        growth: growth,
                        size: 26,
                        dotColor: vm.connected ? c.online : c.offline,
                      ),
                    )
                  else
                    _BrandEmblem(
                      size: 24,
                      dotColor: vm.connected ? c.online : c.offline,
                    ),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Text(
                              '轻芽',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: _islandFg,
                                height: 1.15,
                              ),
                            ),
                            if (vm.sproutEnabled) ...[
                              const SizedBox(width: 6),
                              Flexible(
                                child: _OptionalOverlayTooltip(
                                  message:
                                      '${growth.hintText}\n${growth.stage.descriptionZh}',
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 1.5,
                                    ),
                                    decoration: BoxDecoration(
                                      color: stageAccent.withValues(alpha: 0.14),
                                      borderRadius: BorderRadius.circular(999),
                                      border: Border.all(
                                        color:
                                            stageAccent.withValues(alpha: 0.30),
                                        width: 0.6,
                                      ),
                                    ),
                                    child: Text(
                                      growth.stage.shortTag,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 9.5,
                                        fontWeight: FontWeight.w600,
                                        color: stageAccent,
                                        height: 1.15,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 1),
                        Text(
                          '${vm.onlineMachines} 在线 · 今日 $todayTokensText${costText != null ? ' · $costText' : ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 10.5,
                            color: _islandMuted,
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (widget.onOpenMain != null) ...[
                    Material(
                      color: _islandElevated,
                      borderRadius: BorderRadius.circular(999),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(999),
                        hoverColor: _islandHighlight,
                        onTap: widget.onOpenMain,
                        child: Container(
                          height: 26,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: Colors.white.withValues(alpha: 0.10),
                              width: 0.7,
                            ),
                          ),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.open_in_new_rounded,
                                size: 12,
                                color: _islandSecondary,
                              ),
                              SizedBox(width: 4),
                              Text(
                                '主窗口',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: _islandFg,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                  if (widget.onCollapse != null)
                    Tooltip(
                      message: '收起',
                      child: Material(
                        color: Colors.transparent,
                        shape: const CircleBorder(),
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          hoverColor: _islandHighlight,
                          onTap: widget.onCollapse,
                          child: const SizedBox(
                            width: 26,
                            height: 26,
                            child: Icon(
                              Icons.keyboard_arrow_up_rounded,
                              color: _islandMuted,
                              size: 17,
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (widget.onCloseIsland != null) ...[
                    const SizedBox(width: 2),
                    Tooltip(
                      message: '关闭灵动岛',
                      child: Material(
                        color: Colors.transparent,
                        shape: const CircleBorder(),
                        child: InkWell(
                          key: const Key('island-close-button'),
                          customBorder: const CircleBorder(),
                          hoverColor: c.confirm.withValues(alpha: 0.18),
                          onTap: widget.onCloseIsland,
                          child: const SizedBox(
                            width: 26,
                            height: 26,
                            child: Icon(
                              Icons.close_rounded,
                              color: _islandMuted,
                              size: 15,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            // 统一凹槽式状态分段筛选
            if (all.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 9),
                child: Container(
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    color: _islandElevated,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: _islandDivider, width: 0.7),
                  ),
                  child: Row(
                    children: [
                      _SegmentTab(
                        label: '全部',
                        count: all.length,
                        selected: _filter == null,
                        color: _islandFg,
                        onTap: () => setState(() => _filter = null),
                      ),
                      _SegmentTab(
                        label: '待确认',
                        count: vm.confirmCount,
                        selected: _filter == SessionState.confirm,
                        color: c.confirm,
                        onTap: () =>
                            setState(() => _filter = SessionState.confirm),
                      ),
                      _SegmentTab(
                        label: '工作中',
                        count: vm.workingCount,
                        selected: _filter == SessionState.working,
                        color: c.working,
                        onTap: () =>
                            setState(() => _filter = SessionState.working),
                      ),
                      _SegmentTab(
                        label: '已完成',
                        count: vm.doneCount,
                        selected: _filter == SessionState.done,
                        color: c.done,
                        onTap: () =>
                            setState(() => _filter = SessionState.done),
                      ),
                    ],
                  ),
                ),
              ),
            if (vm.sproutEnabled && vm.connected)
              SizedBox(
                height: 1.5,
                child: Stack(
                  children: [
                    const Positioned.fill(
                      child: ColoredBox(color: _islandDivider),
                    ),
                    FractionallySizedBox(
                      widthFactor: growth.stageProgress.clamp(0.03, 1.0),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            colors: [
                              stageAccent.withValues(alpha: 0.30),
                              stageAccent.withValues(alpha: 0.85),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              )
            else
              Container(height: 1, color: _islandDivider),
            // 会话列表区
            Expanded(
              child: visible.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (all.isEmpty && vm.sproutEnabled)
                            QingyaSproutBadge(
                              growth: growth,
                              size: 36,
                            )
                          else
                            Icon(
                              all.isEmpty
                                  ? Icons.check_circle_outline_rounded
                                  : Icons.filter_list_off_rounded,
                              size: 20,
                              color: _islandMuted,
                            ),
                          const SizedBox(height: 6),
                          Text(
                            all.isEmpty ? '当前暂无活跃会话' : '该状态下暂无会话',
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                              color: _islandSecondary,
                            ),
                          ),
                          if (all.isEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              vm.sproutEnabled
                                  ? growth.hintText
                                  : '有状态变化时会自动弹出提醒',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 10.5,
                                color: _islandMuted,
                              ),
                            ),
                          ],
                        ],
                      ),
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
                      itemCount: visible.length.clamp(0, 8),
                      separatorBuilder: (_, __) => const SizedBox(height: 6),
                      itemBuilder: (context, i) {
                        final s = visible[i];
                        final ann = IslandAnnouncement.fromSession(s);
                        final color = c.stateColor(s.state);
                        return _SessionTile(
                          session: s,
                          announcement: ann,
                          stateColor: color,
                          onTap: () => widget.onOpenSession(s),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SessionTile extends StatelessWidget {
  const _SessionTile({
    required this.session,
    required this.announcement,
    required this.stateColor,
    required this.onTap,
  });

  final Session session;
  final IslandAnnouncement announcement;
  final Color stateColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final isConfirm = session.state == SessionState.confirm;
    return Material(
      color: _islandElevated,
      borderRadius: BorderRadius.circular(11),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        hoverColor: _islandHighlight,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.fromLTRB(9, 8, 9, 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(11),
            border: Border.all(
              color: isConfirm
                  ? stateColor.withValues(alpha: 0.36)
                  : _islandDivider,
              width: 0.8,
            ),
          ),
          child: Row(
            children: [
              Container(
                width: 2.5,
                height: 28,
                decoration: BoxDecoration(
                  color: stateColor,
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
              const SizedBox(width: 8),
              AgentIcon(
                agent: session.agent,
                size: 16,
                monochromeColor: _islandFg,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Row(
                            children: [
                              Flexible(
                                flex: 3,
                                child: Text(
                                  announcement.projectLabel,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    color: _islandFg,
                                    height: 1.2,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Flexible(
                                flex: 2,
                                child: Text(
                                  '${announcement.machineName} · ${announcement.agentLabel}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 10,
                                    color: _islandMuted,
                                    height: 1.2,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          formatDurationShort(session.startedAt),
                          style: const TextStyle(
                            fontSize: 10,
                            color: _islandMuted,
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        Text(
                          announcement.state.labelZh,
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: stateColor,
                          ),
                        ),
                        const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 4),
                          child: Text(
                            '·',
                            style: TextStyle(fontSize: 10, color: _islandMuted),
                          ),
                        ),
                        Expanded(
                          child: Text(
                            announcement.prompt,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 11,
                              color: _islandSecondary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              const Icon(
                Icons.chevron_right_rounded,
                size: 15,
                color: _islandMuted,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SegmentTab extends StatelessWidget {
  const _SegmentTab({
    required this.label,
    required this.count,
    required this.selected,
    required this.color,
    required this.onTap,
  });

  final String label;
  final int count;
  final bool selected;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: QingyaTapScale(
        onTap: onTap,
        pressedScale: 0.96,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: AnimatedContainer(
            duration: QingyaMotion.duration(context, QingyaMotion.fast),
            curve: QingyaMotion.enterCurve,
          padding: const EdgeInsets.symmetric(vertical: 4.5),
          decoration: BoxDecoration(
            color: selected ? _islandHighlight : Colors.transparent,
            borderRadius: BorderRadius.circular(7),
            border: selected
                ? Border.all(
                    color: Colors.white.withValues(alpha: 0.08),
                    width: 0.7,
                  )
                : null,
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected ? color : _islandMuted,
                ),
              ),
              const SizedBox(width: 3),
              Text(
                '$count',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  color: selected ? color : _islandSecondary,
                  fontFeatures: kTabularFigures,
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

/// 仅在祖先存在 Overlay 时启用 Tooltip，防止独立悬浮窗场景下触发 No Overlay 报错灰块。
class _OptionalOverlayTooltip extends StatelessWidget {
  const _OptionalOverlayTooltip({
    required this.message,
    required this.child,
  });

  final String message;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (Overlay.maybeOf(context) == null) return child;
    return Tooltip(
      message: message,
      preferBelow: true,
      child: child,
    );
  }
}

class _HairlineSep extends StatelessWidget {
  const _HairlineSep();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 1,
      height: 11,
      margin: const EdgeInsets.symmetric(horizontal: 8),
      color: Colors.white.withValues(alpha: 0.12),
    );
  }
}

class _BrandEmblem extends StatelessWidget {
  const _BrandEmblem({
    required this.size,
    required this.dotColor,
  });

  final double size;
  final Color dotColor;

  @override
  Widget build(BuildContext context) {
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: _islandElevated,
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.14),
              width: 0.8,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: QingyaBrandMark(size: size, monochrome: true),
        ),
        Positioned(
          right: -1,
          bottom: -1,
          child: Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              color: dotColor,
              shape: BoxShape.circle,
              border: Border.all(color: _islandBg, width: 1.4),
            ),
          ),
        ),
      ],
    );
  }
}

class _BreathingMicroDot extends StatefulWidget {
  const _BreathingMicroDot({
    required this.color,
    this.size = 4.5,
  });

  final Color color;
  final double size;

  @override
  State<_BreathingMicroDot> createState() => _BreathingMicroDotState();
}

class _BreathingMicroDotState extends State<_BreathingMicroDot>
    with SingleTickerProviderStateMixin {
  late final QingyaThrottledLoop _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = QingyaThrottledLoop(
      vsync: this,
      period: const Duration(milliseconds: 1500),
      minFrameInterval: QingyaMotion.islandLoopFrameInterval,
      reverse: true,
      initialValue: 0.6,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (QingyaMotion.isReduced(context)) {
      _ctrl.stop(resetValue: 0.6);
    } else {
      _ctrl.start();
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (_, __) {
        final t = Curves.easeInOut.transform(_ctrl.value);
        return Container(
          width: widget.size,
          height: widget.size,
          decoration: BoxDecoration(
            color: widget.color.withValues(alpha: 0.72 + 0.28 * t),
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(
                color: widget.color.withValues(alpha: 0.20 + 0.35 * t),
                blurRadius: 4,
                spreadRadius: 0.5,
              ),
            ],
          ),
        );
      },
    );
  }
}

BoxDecoration _obsidianFill(BorderRadius borderRadius) {
  return BoxDecoration(
    borderRadius: borderRadius,
    gradient: const LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      stops: [0.0, 0.35, 1.0],
      colors: [
        Color(0xF7181B22),
        Color(0xF70D0F14),
        Color(0xF70A0B0F),
      ],
    ),
  );
}

/// 统一黑曜石外壳：精细 1px 高光描边 + 受控接触阴影（严格落在 Windows 透明窗口安全边距内，不裁切黑边）。
class _ObsidianShell extends StatefulWidget {
  const _ObsidianShell({
    required this.child,
    required this.borderRadius,
    this.accent,
    this.pulse = false,
    this.compactShadow = false,
  });

  final Widget child;
  final BorderRadius borderRadius;
  final Color? accent;
  final bool pulse;
  final bool compactShadow;

  @override
  State<_ObsidianShell> createState() => _ObsidianShellState();
}

class _ObsidianShellState extends State<_ObsidianShell>
    with SingleTickerProviderStateMixin {
  QingyaThrottledLoop? _pulse;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncPulse();
  }

  @override
  void didUpdateWidget(covariant _ObsidianShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncPulse();
  }

  void _syncPulse() {
    final shouldPulse =
        widget.pulse && !QingyaMotion.isReduced(context);
    if (shouldPulse && _pulse == null) {
      _pulse = QingyaThrottledLoop(
        vsync: this,
        period: const Duration(milliseconds: 1600),
        minFrameInterval: QingyaMotion.islandLoopFrameInterval,
        reverse: true,
      )..start();
    } else if (!shouldPulse && _pulse != null) {
      _pulse!.dispose();
      _pulse = null;
    }
  }

  @override
  void dispose() {
    _pulse?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    Widget shell(double t) {
      final accent = widget.accent;
      final Color borderColor;
      if (accent != null && widget.pulse) {
        borderColor = accent.withValues(alpha: 0.28 + 0.28 * t);
      } else if (accent != null) {
        borderColor = Color.lerp(
          Colors.white.withValues(alpha: 0.14),
          accent.withValues(alpha: 0.34),
          0.45,
        )!;
      } else {
        borderColor = Colors.white.withValues(alpha: 0.14);
      }

      return Container(
        decoration: BoxDecoration(
          borderRadius: widget.borderRadius,
          border: Border.all(color: borderColor, width: 0.85),
          boxShadow: widget.compactShadow
              ? [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.36),
                    blurRadius: 3,
                    offset: const Offset(0, 1),
                  ),
                ]
              : [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.44),
                    blurRadius: 8,
                    spreadRadius: -1,
                    offset: const Offset(0, 3),
                  ),
                ],
        ),
        clipBehavior: Clip.antiAlias,
        child: widget.child,
      );
    }

    final ctrl = _pulse;
    if (ctrl == null) return shell(0.5);
    return AnimatedBuilder(
      animation: ctrl,
      builder: (_, __) => shell(Curves.easeInOut.transform(ctrl.value)),
    );
  }
}
