import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/desktop/desktop_platform.dart';
import '../../data/desktop/island_controller.dart';
import '../../data/desktop/island_models.dart';
import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../theme/qingya_theme.dart';
import '../widgets/common/brand_mark.dart';

const _islandBg = Color(0xF00B0E14);
const _islandSurface = Color(0xFF161B26);
const _islandBorder = Color(0x1EFFFFFF);
const _islandFg = Color(0xFFF0F2F7);
const _islandMuted = Color(0xFF8C96AA);

BoxDecoration _islandGlassDecoration(BorderRadius borderRadius) {
  return BoxDecoration(
    color: _islandBg,
    borderRadius: borderRadius,
    gradient: LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: [
        Colors.white.withValues(alpha: 0.08),
        Colors.white.withValues(alpha: 0.01),
      ],
    ),
  );
}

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

/// 顶栏灵动岛主画布：
/// 1. 微胶囊常驻态（呼吸点 + 状态数字徽标）
/// 2. 悬停胶囊态（在线设备 · 进行中 · 今日用量与费用）
/// 3. 克制微光描边播报态
/// 4. 迷你指挥面板（状态一键过滤 + 今日消耗微条 + 一键打开主窗口 + 紧凑会话卡）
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
      duration: const Duration(milliseconds: 240),
    );
    if (widget.standalone) {
      _enter.forward(from: 0);
    } else {
      _enter.value = 1;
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
      unawaited(_enter.forward(from: 0));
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

  @override
  Widget build(BuildContext context) {
    final viewModel = widget.viewModel;
    if (!viewModel.isVisible) return const SizedBox.shrink();

    final size = _visualSize(viewModel);
    final duration = _morphDuration(_lastPhase, viewModel.phase);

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
            child: AnimatedContainer(
              duration: duration,
              curve: Curves.easeOutCubic,
              width: widget.fillHost ? double.infinity : size.$1,
              height: size.$2,
              alignment: Alignment.topCenter,
              clipBehavior: Clip.none,
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 170),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                transitionBuilder: (child, anim) => FadeTransition(
                  opacity: anim,
                  child: ScaleTransition(
                    scale: Tween<double>(begin: 0.97, end: 1.0).animate(anim),
                    child: child,
                  ),
                ),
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
                    onAnnouncementFinished: widget.onAnnouncementFinished,
                  ),
                ),
              ),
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
    this.onAnnouncementFinished,
    this.fillHost = false,
  });

  final IslandViewModel viewModel;
  final void Function(Session session) onOpenSession;
  final VoidCallback? onOpenMain;
  final VoidCallback? onCollapse;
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
      return _MicroCapsuleStrip(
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
    );
  }
}

/// 精致微胶囊常驻态：带状态呼吸点、微缩标与待确认/工作中数字徽标。
class _MicroCapsuleStrip extends StatelessWidget {
  const _MicroCapsuleStrip({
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

    return _PulseBorderShell(
      accent: accent,
      pulse: confirm > 0 || working > 0,
      borderRadius: BorderRadius.circular(999),
      child: Container(
        width: fillHost ? double.infinity : kIslandStripWidth,
        height: kIslandStripHeight,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: _islandGlassDecoration(BorderRadius.circular(999)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _PulseDot(color: viewModel.connected ? accent : _islandMuted),
            const SizedBox(width: 7),
            if (!viewModel.connected)
              const Expanded(
                child: Text(
                  '未连接',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: _islandMuted,
                  ),
                ),
              )
            else if (!hasActive)
              const Expanded(
                child: Text(
                  '轻芽 · 空闲',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: _islandMuted,
                  ),
                ),
              )
            else ...[
              if (confirm > 0) ...[
                _TinyCountBadge(color: c.confirm, count: confirm, label: '待'),
                const SizedBox(width: 5),
              ],
              if (working > 0) ...[
                _TinyCountBadge(color: c.working, count: working, label: '工'),
                const SizedBox(width: 5),
              ],
              if (done > 0 && confirm == 0)
                _TinyCountBadge(color: c.done, count: done, label: '完'),
              const Spacer(),
              Text(
                IslandViewModel.formatLiveTokens(viewModel.todayTokens),
                style: const TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  color: _islandMuted,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _TinyCountBadge extends StatelessWidget {
  const _TinyCountBadge({
    required this.color,
    required this.count,
    required this.label,
  });

  final Color color;
  final int count;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.2),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        '$label$count',
        style: TextStyle(
          fontSize: 9.5,
          fontWeight: FontWeight.w700,
          color: color,
          height: 1.1,
          fontFeatures: kTabularFigures,
        ),
      ),
    );
  }
}

/// 悬停胶囊态：展示在线设备、进行中任务、今日消耗与估算费用。
class _HoverCapsule extends StatelessWidget {
  const _HoverCapsule({
    required this.viewModel,
    required this.accent,
    this.fillHost = false,
  });

  final IslandViewModel viewModel;
  final Color accent;
  final bool fillHost;

  @override
  Widget build(BuildContext context) {
    final summary =
        viewModel.connected ? viewModel.liveSummaryLine : '轻芽 · 未连接';
    final costText = viewModel.todayCostUsd == null
        ? null
        : formatUsd(viewModel.todayCostUsd);

    return _PulseBorderShell(
      accent: accent,
      pulse: viewModel.confirmCount > 0,
      borderRadius: BorderRadius.circular(999),
      child: Container(
        width: fillHost ? double.infinity : kIslandHoverWidth,
        height: kIslandHoverHeight,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: _islandGlassDecoration(BorderRadius.circular(999)),
        child: Row(
          children: [
            _AppBadge(accent: accent, size: 24),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                summary,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: _islandFg,
                  fontFeatures: kTabularFigures,
                  height: 1.15,
                ),
              ),
            ),
            if (costText != null) ...[
              const SizedBox(width: 6),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: _islandSurface,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  costText,
                  style: const TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: _islandMuted,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
            ],
            const SizedBox(width: 4),
            const Icon(
              Icons.keyboard_arrow_down_rounded,
              size: 16,
              color: _islandMuted,
            ),
          ],
        ),
      ),
    );
  }
}

/// 通知播报态：克制的状态色外缘微光描边 + 清晰分层文字，去掉遮字的整条扫光。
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
    with SingleTickerProviderStateMixin {
  late final AnimationController _marquee;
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
    const totalMs = kIslandAnnounceSeconds * 1000;
    _finishTimer = Timer(const Duration(milliseconds: totalMs), () {
      if (_finished || !mounted) return;
      _finished = true;
      widget.onFinished?.call();
    });
    if (_needsMarquee) {
      _marquee.duration = const Duration(milliseconds: totalMs);
      unawaited(_marquee.forward(from: 0));
    }
  }

  @override
  void dispose() {
    _finishTimer?.cancel();
    _marquee.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.announcement;
    return _PulseBorderShell(
      accent: widget.accent,
      pulse: true,
      borderRadius: BorderRadius.circular(20),
      child: Container(
        width: widget.fillHost ? double.infinity : kIslandAnnounceWidth,
        height: kIslandAnnounceHeight,
        padding: const EdgeInsets.symmetric(horizontal: 13),
        decoration: _islandGlassDecoration(BorderRadius.circular(20)),
        child: Row(
          children: [
            _AppBadge(accent: widget.accent, size: 28, glowing: true),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 1.5,
                        ),
                        decoration: BoxDecoration(
                          color: widget.accent.withValues(alpha: 0.2),
                          borderRadius: BorderRadius.circular(5),
                        ),
                        child: Text(
                          a.state.labelZh,
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w700,
                            color: widget.accent,
                            height: 1.1,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '${a.machineName} · ${a.agentLabel} · ${a.projectLabel}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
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
                          final overflow =
                              (_textWidth - _viewWidth).clamp(0.0, 4000.0);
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
                              color: _islandMuted,
                              height: 1.15,
                            ),
                          ),
                        ),
                      ),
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

/// 迷你指挥面板展开态：状态胶囊一键过滤 + 今日消耗微条 + 一键打开主窗 + 紧凑会话列表。
class _CommandPanel extends StatefulWidget {
  const _CommandPanel({
    required this.viewModel,
    required this.accent,
    required this.onOpenSession,
    this.onOpenMain,
    this.onCollapse,
    this.fillHost = false,
  });

  final IslandViewModel viewModel;
  final Color accent;
  final void Function(Session session) onOpenSession;
  final VoidCallback? onOpenMain;
  final VoidCallback? onCollapse;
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

    return _PulseBorderShell(
      accent: widget.accent,
      pulse: false,
      borderRadius: BorderRadius.circular(20),
      child: Container(
        width: widget.fillHost ? double.infinity : kIslandCardWidth,
        height: height,
        decoration: _islandGlassDecoration(BorderRadius.circular(20)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 顶栏：品牌 + 实时摘要 + 打开主窗 + 收起
            Padding(
              padding: const EdgeInsets.fromLTRB(13, 11, 8, 8),
              child: Row(
                children: [
                  _AppBadge(accent: widget.accent, size: 26),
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
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                                color: _islandFg,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Container(
                              width: 6,
                              height: 6,
                              decoration: BoxDecoration(
                                color: vm.connected ? c.online : c.offline,
                                shape: BoxShape.circle,
                              ),
                            ),
                          ],
                        ),
                        Text(
                          '${vm.onlineMachines} 台在线 · 今日 $todayTokensText${costText != null ? ' · $costText' : ''}',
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
                  if (widget.onOpenMain != null)
                    TextButton.icon(
                      onPressed: widget.onOpenMain,
                      style: TextButton.styleFrom(
                        foregroundColor: _islandFg,
                        backgroundColor: Colors.white.withValues(alpha: 0.08),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        minimumSize: const Size(0, 26),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                      icon: const Icon(Icons.open_in_new_rounded, size: 12),
                      label: const Text(
                        '主窗口',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  if (widget.onCollapse != null)
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      onPressed: widget.onCollapse,
                      icon: const Icon(
                        Icons.keyboard_arrow_up_rounded,
                        color: _islandMuted,
                        size: 18,
                      ),
                    ),
                ],
              ),
            ),
            // 状态一键过滤条
            if (all.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                child: Row(
                  children: [
                    _IslandFilterChip(
                      label: '全部',
                      count: all.length,
                      selected: _filter == null,
                      color: c.primary,
                      onTap: () => setState(() => _filter = null),
                    ),
                    const SizedBox(width: 6),
                    _IslandFilterChip(
                      label: '待确认',
                      count: vm.confirmCount,
                      selected: _filter == SessionState.confirm,
                      color: c.confirm,
                      onTap: () =>
                          setState(() => _filter = SessionState.confirm),
                    ),
                    const SizedBox(width: 6),
                    _IslandFilterChip(
                      label: '工作中',
                      count: vm.workingCount,
                      selected: _filter == SessionState.working,
                      color: c.working,
                      onTap: () =>
                          setState(() => _filter = SessionState.working),
                    ),
                    const SizedBox(width: 6),
                    _IslandFilterChip(
                      label: '完成',
                      count: vm.doneCount,
                      selected: _filter == SessionState.done,
                      color: c.done,
                      onTap: () => setState(() => _filter = SessionState.done),
                    ),
                  ],
                ),
              ),
            ],
            Container(height: 1, color: _islandBorder),
            // 会话列表区
            Expanded(
              child: visible.isEmpty
                  ? Center(
                      child: Text(
                        all.isEmpty ? '当前没有活跃会话，有新动态时会立即提醒' : '该状态下暂无会话',
                        style: const TextStyle(
                          fontSize: 11.5,
                          color: _islandMuted,
                        ),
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
                        return Material(
                          color: Colors.white.withValues(alpha: 0.055),
                          borderRadius: BorderRadius.circular(12),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            hoverColor: Colors.white.withValues(alpha: 0.08),
                            onTap: () => widget.onOpenSession(s),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 11,
                                vertical: 8,
                              ),
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: s.state == SessionState.confirm
                                      ? color.withValues(alpha: 0.38)
                                      : Colors.white.withValues(alpha: 0.07),
                                  width: 0.8,
                                ),
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            Container(
                                              width: 6.5,
                                              height: 6.5,
                                              decoration: BoxDecoration(
                                                color: color,
                                                shape: BoxShape.circle,
                                              ),
                                            ),
                                            const SizedBox(width: 5),
                                            Text(
                                              ann.state.labelZh,
                                              style: TextStyle(
                                                fontSize: 10.5,
                                                fontWeight: FontWeight.w600,
                                                color: color,
                                              ),
                                            ),
                                            const SizedBox(width: 6),
                                            Expanded(
                                              child: Text(
                                                '${ann.machineName} · ${ann.agentLabel} · ${ann.projectLabel}',
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: const TextStyle(
                                                  fontSize: 10.5,
                                                  fontWeight: FontWeight.w600,
                                                  color: _islandFg,
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 4),
                                            Text(
                                              formatDurationShort(
                                                s.startedAt,
                                              ),
                                              style: const TextStyle(
                                                fontSize: 10,
                                                color: _islandMuted,
                                                fontFeatures: kTabularFigures,
                                              ),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(height: 3),
                                        Text(
                                          ann.prompt,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 11,
                                            color: _islandMuted,
                                          ),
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
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _IslandFilterChip extends StatelessWidget {
  const _IslandFilterChip({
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
      child: Material(
        color: selected
            ? color.withValues(alpha: 0.22)
            : Colors.white.withValues(alpha: 0.055),
        borderRadius: BorderRadius.circular(999),
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 4.5),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(999),
              border: Border.all(
                color: selected
                    ? color.withValues(alpha: 0.45)
                    : Colors.white.withValues(alpha: 0.08),
                width: 0.8,
              ),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: selected ? color : _islandMuted,
                  ),
                ),
                const SizedBox(width: 3),
                Text(
                  '$count',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: selected ? color : _islandFg,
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

class _PulseDot extends StatefulWidget {
  const _PulseDot({required this.color});

  final Color color;

  @override
  State<_PulseDot> createState() => _PulseDotState();
}

class _PulseDotState extends State<_PulseDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1400),
    )..repeat(reverse: true);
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
        final glow = 0.25 + 0.45 * _ctrl.value;
        return Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(
            color: widget.color,
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(
                color: widget.color.withValues(alpha: glow),
                blurRadius: 6,
                spreadRadius: 1,
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 克制微光描边壳：只做精细 1px 描边与轻微外阴影，避免炫目遮字。
class _PulseBorderShell extends StatefulWidget {
  const _PulseBorderShell({
    required this.accent,
    required this.child,
    required this.borderRadius,
    this.pulse = false,
  });

  final Color accent;
  final Widget child;
  final BorderRadius borderRadius;
  final bool pulse;

  @override
  State<_PulseBorderShell> createState() => _PulseBorderShellState();
}

class _PulseBorderShellState extends State<_PulseBorderShell>
    with SingleTickerProviderStateMixin {
  AnimationController? _pulse;

  @override
  void initState() {
    super.initState();
    if (widget.pulse) {
      _pulse = AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 1600),
      )..repeat(reverse: true);
    }
  }

  @override
  void didUpdateWidget(covariant _PulseBorderShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.pulse && _pulse == null) {
      _pulse = AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 1600),
      )..repeat(reverse: true);
    } else if (!widget.pulse && _pulse != null) {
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
      final borderColor = widget.pulse
          ? widget.accent.withValues(alpha: 0.34 + 0.32 * t)
          : Color.lerp(
              Colors.white.withValues(alpha: 0.14),
              widget.accent.withValues(alpha: 0.28),
              0.35,
            )!;
      return Container(
        decoration: BoxDecoration(
          borderRadius: widget.borderRadius,
          border: Border.all(
            color: borderColor,
            width: 0.9,
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.42),
              blurRadius: 24,
              spreadRadius: -4,
              offset: const Offset(0, 10),
            ),
            if (widget.pulse)
              BoxShadow(
                color: widget.accent.withValues(alpha: 0.12 + 0.12 * t),
                blurRadius: 16,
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

class _AppBadge extends StatelessWidget {
  const _AppBadge({
    required this.accent,
    required this.size,
    this.glowing = false,
  });

  final Color accent;
  final double size;
  final bool glowing;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: accent.withValues(alpha: 0.5)),
        boxShadow: glowing
            ? [
                BoxShadow(
                  color: accent.withValues(alpha: 0.35),
                  blurRadius: 8,
                ),
              ]
            : null,
      ),
      clipBehavior: Clip.antiAlias,
      child: QingyaBrandMark(size: size, monochrome: !glowing),
    );
  }
}
