import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/desktop/desktop_platform.dart';
import '../../data/desktop/island_models.dart';
import '../../data/repo/status_repository.dart';
import '../../domain/models.dart';
import '../../theme/qingya_theme.dart';
import '../desktop/island_bar.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/glass_surface.dart';

/// 灵动岛交互预览画布（自适应手机与桌面屏幕，无溢出）。
class IslandPreviewPage extends ConsumerStatefulWidget {
  const IslandPreviewPage({super.key});

  @override
  ConsumerState<IslandPreviewPage> createState() => _IslandPreviewPageState();
}

class _IslandPreviewPageState extends ConsumerState<IslandPreviewPage> {
  int _mode = 0; // 0: 微胶囊, 1: 悬停胶囊, 2: 播报态, 3: 展开面板

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final wide = isWideLayout(context);
    final status = ref.watch(statusRepositoryProvider);
    final active = status.activeSessions;
    final online = status.machines.where((m) => m.online).length;
    final working =
        active.where((s) => s.state == SessionState.working).length;
    final sample = active.isNotEmpty
        ? active.first
        : const Session(
            machineId: 'm-thinkbook',
            machineName: 'ThinkPad-X1',
            agent: 'claude',
            sessionId: 'preview-1',
            displayName: 'auth-service',
            state: SessionState.confirm,
            message: '优化登录逻辑，修复并发刷新问题',
          );

    final vm = IslandViewModel.fromSessions(
      active.isNotEmpty ? active : [sample],
      phase: switch (_mode) {
        0 => IslandPhase.strip,
        1 => IslandPhase.hover,
        _ => IslandPhase.card,
      },
      pinned: _mode == 3,
      announcement: _mode == 2 ? IslandAnnouncement.fromSession(sample) : null,
      connected: true,
      onlineMachines: online > 0 ? online : 3,
      workingSessions: working > 0 ? working : 2,
      todayTokens: 45883193,
      todayCostUsd: 12.34,
    );

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: '灵动岛预览',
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
                  20,
                  wide ? 24 : 16,
                  MediaQuery.paddingOf(context).bottom + 24,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 460),
                      child: Container(
                        width: double.infinity,
                        height: 396,
                        padding: const EdgeInsets.fromLTRB(12, 18, 12, 16),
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
                            height: 360,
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
                    ),
                    const SizedBox(height: 14),
                    Text(
                      '点击上方按钮切换形态，或直接点按顶部细条体验展开',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: c.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
