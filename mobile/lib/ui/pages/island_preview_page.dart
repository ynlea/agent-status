import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/desktop/island_models.dart';
import '../../data/repo/status_repository.dart';
import '../../domain/models.dart';
import '../../theme/qingya_theme.dart';
import '../desktop/island_bar.dart';
import '../widgets/common/dashboard_card.dart';

/// 灵动岛交互预览画布（方便在网页或非 Windows 环境直接检视 4 种岛形态）。
class IslandPreviewPage extends ConsumerStatefulWidget {
  const IslandPreviewPage({super.key});

  @override
  ConsumerState<IslandPreviewPage> createState() => _IslandPreviewPageState();
}

class _IslandPreviewPageState extends ConsumerState<IslandPreviewPage> {
  int _mode = 0; // 0: 微胶囊, 1: 悬停胶囊, 2: 播报态, 3: 迷你指挥面板

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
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
            message: '优化登录逻辑，修复并发刷新 token 竞态问题',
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
      body: SafeArea(
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.fromLTRB(8, 8, 12, 8),
              decoration: BoxDecoration(
                color: c.card,
                border: Border(bottom: BorderSide(color: c.border)),
              ),
              child: Row(
                children: [
                  IconButton(
                    onPressed: () => context.pop(),
                    icon: Icon(
                      Icons.arrow_back_ios_new_rounded,
                      size: 17,
                      color: c.textPrimary,
                    ),
                  ),
                  Text(
                    '灵动岛交互预览',
                    style: TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w700,
                      color: c.textPrimary,
                    ),
                  ),
                  const Spacer(),
                  SegmentedToggle<int>(
                    compact: true,
                    value: _mode,
                    options: const [
                      (0, '微胶囊'),
                      (1, '悬停态'),
                      (2, '通知播报'),
                      (3, '指挥面板'),
                    ],
                    onChanged: (v) => setState(() => _mode = v),
                  ),
                ],
              ),
            ),
            Expanded(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // 模拟桌面壁纸顶部舞台
                      Container(
                        width: 460,
                        height: 390,
                        padding: const EdgeInsets.only(top: 16),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(18),
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: c.isDark
                                ? const [Color(0xFF1F2430), Color(0xFF16161C)]
                                : const [Color(0xFFE7E2D8), Color(0xFFDAD4C8)],
                          ),
                          border: Border.all(color: c.border),
                        ),
                        child: IslandSurface(
                          viewModel: vm,
                          onOpenSession: (s) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text('点击会话：${s.title}')),
                            );
                          },
                          onOpenMain: () {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('触发：恢复主窗口')),
                            );
                          },
                          onTap: () =>
                              setState(() => _mode = _mode == 3 ? 0 : 3),
                          onCollapse: () => setState(() => _mode = 0),
                          onAnnouncementFinished: () =>
                              setState(() => _mode = 0),
                        ),
                      ),
                      const SizedBox(height: 14),
                      Text(
                        '点击上方按钮切换 4 种形态，或直接点击微胶囊体验展开与状态过滤',
                        style: TextStyle(
                          fontSize: 12,
                          color: c.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
