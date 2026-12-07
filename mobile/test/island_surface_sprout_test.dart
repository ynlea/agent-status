import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/desktop/island_models.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/desktop/island_bar.dart';
import 'package:qingya/ui/widgets/common/agent_icon.dart';
import 'package:qingya/ui/widgets/common/qingya_sprout.dart';

Session _session({
  required String id,
  required String agent,
  required SessionState state,
}) {
  return Session(
    machineId: 'm1',
    machineName: 'ThinkPad-X1',
    agent: agent,
    sessionId: id,
    displayName: 'agent-status',
    state: state,
    message: '实现灵动岛嫩芽与工具图标',
  );
}

void main() {
  testWidgets('IslandSurface renders sprout stage and official agent icons',
      (tester) async {
    final sessions = [
      _session(id: '1', agent: 'claude', state: SessionState.confirm),
      _session(id: '2', agent: 'codex', state: SessionState.working),
      _session(id: '3', agent: 'antigravity', state: SessionState.done),
    ];
    final cardVm = IslandViewModel.fromSessions(
      sessions,
      phase: IslandPhase.card,
      pinned: true,
      connected: true,
      onlineMachines: 2,
      workingSessions: 1,
      todayTokens: 12000000,
      todayEvents: 35,
      todayCostUsd: 3.21,
      sproutEnabled: true,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: QingyaTheme.dark(),
        home: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: Scaffold(
            body: Center(
              child: SizedBox(
                width: 420,
                height: 360,
                child: IslandSurface(
                  viewModel: cardVm,
                  onOpenSession: (_) {},
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(QingyaSproutBadge), findsOneWidget);
    expect(find.byType(AgentIcon), findsNWidgets(3));
    expect(find.textContaining('Lv.'), findsOneWidget);

    final annVm = cardVm.copyWith(
      pinned: false,
      announcement: IslandAnnouncement.fromSession(sessions.first),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: QingyaTheme.dark(),
        home: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: Scaffold(
            body: Center(
              child: SizedBox(
                width: 420,
                height: 120,
                child: IslandSurface(
                  viewModel: annVm,
                  onOpenSession: (_) {},
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byType(AgentIcon), findsOneWidget);

    final hoverVm = cardVm.copyWith(
      phase: IslandPhase.hover,
      pinned: false,
      clearAnnouncement: true,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: QingyaTheme.dark(),
        home: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: Scaffold(
            body: Center(
              child: SizedBox(
                width: 400,
                height: 80,
                child: IslandSurface(
                  viewModel: hoverVm,
                  onOpenSession: (_) {},
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byType(QingyaSproutBadge), findsOneWidget);
    await tester.pump(const Duration(seconds: 11));
  });
}
