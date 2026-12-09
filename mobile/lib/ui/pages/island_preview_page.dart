import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/desktop/desktop_platform.dart';
import '../../data/desktop/island_models.dart';
import '../../data/repo/status_repository.dart';
import '../../domain/agent_meta.dart';
import '../../domain/models.dart';
import '../../domain/sprout_growth.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../desktop/island_bar.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/qingya_sprout.dart';

/// 灵动岛交互预览画布（自适应手机与桌面屏幕，支持预览 4 种岛形态、5 档嫩芽生长与实时状态）。
class IslandPreviewPage extends ConsumerStatefulWidget {
  const IslandPreviewPage({super.key});

  @override
  ConsumerState<IslandPreviewPage> createState() => _IslandPreviewPageState();
}

class _IslandPreviewPageState extends ConsumerState<IslandPreviewPage> {
  int _mode = 3; // 0: 微胶囊, 1: 悬停胶囊, 2: 播报态, 3: 展开面板
  SproutStage _stage = SproutStage.sprout;
  SessionState _previewState = SessionState.working;
  String _previewAgent = 'claude';

  static const _previewAgents = [
    'claude',
    'codex',
    'gemini',
    'antigravity',
    'dsh',
    'opencode',
  ];

  List<Session> _buildPreviewSessions() {
    if (_previewState == SessionState.idle) return const [];
    final primary = Session(
      machineId: 'm-thinkbook',
      machineName: 'ThinkPad-X1',
      agent: _previewAgent,
      sessionId: 'preview-1',
      displayName: 'agent-status',
      state: _previewState,
      message: switch (_previewState) {
        SessionState.confirm => '等待确认：准备执行数据库迁移脚本',
        SessionState.working => '正在重构灵动岛嫩芽与工具图标组件',
        SessionState.done => '已完成单元测试并生成发版校验报告',
        SessionState.idle => '',
      },
      startedAt: DateTime.now().subtract(const Duration(minutes: 6)),
    );
    return [
      primary,
      Session(
        machineId: 'm-workstation',
        machineName: 'Ubuntu-Dev',
        agent: _previewAgent == 'codex' ? 'antigravity' : 'codex',
        sessionId: 'preview-2',
        displayName: 'mobile-ui',
        state: SessionState.working,
        message: '核对 26 个工具官方矢量图标适配效果',
        startedAt: DateTime.now().subtract(const Duration(minutes: 14)),
      ),
      Session(
        machineId: 'm-thinkbook',
        machineName: 'ThinkPad-X1',
        agent: _previewAgent == 'gemini' ? 'dsh' : 'gemini',
        sessionId: 'preview-3',
        displayName: 'docs-site',
        state: SessionState.done,
        message: '已更新接口文档与安装脚本说明',
        startedAt: DateTime.now().subtract(const Duration(minutes: 28)),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final wide = isWideLayout(context);
    final status = ref.watch(statusRepositoryProvider);
    final online = status.machines.where((m) => m.online).length;

    final previewSessions = _buildPreviewSessions();
    final growth = SproutGrowthState.preview(
      stage: _stage,
      sessionState: _previewState,
    );
    final announceSample = previewSessions.isNotEmpty
        ? previewSessions.first
        : Session(
            machineId: 'm-thinkbook',
            machineName: 'ThinkPad-X1',
            agent: _previewAgent,
            sessionId: 'preview-ann',
            displayName: 'agent-status',
            state: SessionState.confirm,
            message: '等待人工确认：应用最新配置变更',
          );

    final vm = IslandViewModel.fromSessions(
      previewSessions,
      phase: switch (_mode) {
        0 => IslandPhase.strip,
        1 => IslandPhase.hover,
        _ => IslandPhase.card,
      },
      pinned: _mode == 3,
      announcement:
          _mode == 2 ? IslandAnnouncement.fromSession(announceSample) : null,
      connected: true,
      onlineMachines: online > 0 ? online : 3,
      workingSessions: previewSessions
          .where((s) => s.state == SessionState.working)
          .length,
      todayTokens: growth.todayTokens,
      todayCostUsd: switch (_stage) {
        SproutStage.seed => 0.0,
        SproutStage.germinate => 0.86,
        SproutStage.sprout => 3.42,
        SproutStage.flourish => 9.18,
        SproutStage.bloom => 18.64,
      },
      todayEvents: growth.todayEvents,
      sproutEnabled: true,
      sproutOverride: growth,
    );

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: '灵动岛与嫩芽预览',
            maxWidth: 760,
            leading: QingyaHeaderIconButton(
              icon: Icons.arrow_back_ios_new_rounded,
              tooltip: '返回',
              onTap: () =>
                  context.canPop() ? context.pop() : context.go('/settings'),
            ),
            bottom: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: SegmentedToggle<int>(
                compact: !wide,
                value: _mode,
                options: const [
                  (0, '精简细条'),
                  (1, '悬停胶囊'),
                  (2, '通知播报'),
                  (3, '展开面板'),
                ],
                onChanged: (v) => setState(() => _mode = v),
              ),
            ),
          ),
          Expanded(
            child: Center(
              child: SingleChildScrollView(
                physics: const BouncingScrollPhysics(),
                padding: EdgeInsets.fromLTRB(
                  wide ? 24 : 16,
                  18,
                  wide ? 24 : 16,
                  MediaQuery.paddingOf(context).bottom + 24,
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 540),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // 灵动岛实时画布
                      Container(
                        width: double.infinity,
                        height: 368,
                        padding: const EdgeInsets.fromLTRB(12, 18, 12, 14),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(QingyaRadius.lg),
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: c.isDark
                                ? const [Color(0xFF1B202C), Color(0xFF11141B)]
                                : const [Color(0xFFE6ECF5), Color(0xFFDCE3EE)],
                          ),
                          border: Border.all(color: c.hairline),
                          boxShadow: c.floatingShadow,
                        ),
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.topCenter,
                          child: SizedBox(
                            width: kIslandCardWidth + 16,
                            height: 334,
                            child: IslandSurface(
                              viewModel: vm,
                              onOpenSession: (s) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(content: Text('打开会话：${s.title}')),
                                );
                              },
                              onOpenMain: () {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(content: Text('恢复主窗口')),
                                );
                              },
                              onTap: () =>
                                  setState(() => _mode = _mode == 3 ? 0 : 3),
                              onCollapse: () => setState(() => _mode = 0),
                              onAnnouncementFinished: () =>
                                  setState(() => _mode = 0),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),

                      // 5 档嫩芽生长图鉴与切换器
                      DashboardCard(
                        title: '嫩芽成长阶段',
                        subtitle: growth.stage.descriptionZh,
                        trailing: Text(
                          growth.stage.shortTag,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: c.done,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                for (final st in SproutStage.values)
                                  Expanded(
                                    child: QingyaTapScale(
                                      onTap: () =>
                                          setState(() => _stage = st),
                                      pressedScale: 0.96,
                                      child: AnimatedContainer(
                                        duration: QingyaMotion.duration(
                                          context,
                                          QingyaMotion.fast,
                                        ),
                                        margin: const EdgeInsets.symmetric(
                                          horizontal: 3,
                                        ),
                                        padding: const EdgeInsets.symmetric(
                                          vertical: 8,
                                          horizontal: 4,
                                        ),
                                        decoration: BoxDecoration(
                                          color: _stage == st
                                              ? c.doneSoft
                                              : c.surfaceSubtle
                                                  .withValues(alpha: 0.55),
                                          borderRadius: BorderRadius.circular(
                                            QingyaRadius.sm,
                                          ),
                                          border: Border.all(
                                            color: _stage == st
                                                ? c.done.withValues(alpha: 0.5)
                                                : Colors.transparent,
                                          ),
                                        ),
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            QingyaSproutBadge(
                                              growth: SproutGrowthState.preview(
                                                stage: st,
                                                sessionState: _previewState,
                                              ),
                                              size: 32,
                                              animate: _stage == st,
                                            ),
                                            const SizedBox(height: 6),
                                            Text(
                                              st.labelZh,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 11,
                                                fontWeight: _stage == st
                                                    ? FontWeight.w600
                                                    : FontWeight.w500,
                                                color: _stage == st
                                                    ? c.textPrimary
                                                    : c.textSecondary,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 14),
                            Text(
                              '实时情绪状态',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: c.textSecondary,
                              ),
                            ),
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                for (final st in const [
                                  SessionState.idle,
                                  SessionState.working,
                                  SessionState.confirm,
                                  SessionState.done,
                                ])
                                  FilterPill(
                                    label: st.labelZh,
                                    selected: _previewState == st,
                                    dotColor: c.stateColor(st),
                                    onTap: () =>
                                        setState(() => _previewState = st),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 14),
                            Text(
                              '主会话示例工具',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: c.textSecondary,
                              ),
                            ),
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                for (final slug in _previewAgents)
                                  FilterPill(
                                    label: agentDisplayName(slug),
                                    selected: _previewAgent == slug,
                                    agent: slug,
                                    onTap: () =>
                                        setState(() => _previewAgent = slug),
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
        ],
      ),
    );
  }
}
