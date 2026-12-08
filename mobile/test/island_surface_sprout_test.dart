import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/desktop/island_models.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/desktop/island_bar.dart';
import 'package:qingya/ui/widgets/common/agent_icon.dart';
import 'package:qingya/ui/widgets/common/qingya_sprout.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  testWidgets(
      'IslandSurface renders hover and card cleanly inside MaterialApp.builder without Overlay (no grey ErrorWidget)',
      (tester) async {
    final sessions = [
      _session(id: '1', agent: 'claude', state: SessionState.working),
    ];
    final hoverVm = IslandViewModel.fromSessions(
      sessions,
      phase: IslandPhase.hover,
      connected: true,
      onlineMachines: 1,
      workingSessions: 1,
      todayTokens: 6500000,
      todayEvents: 18,
      sproutEnabled: true,
    );
    final cardVm = hoverVm.copyWith(phase: IslandPhase.card, pinned: true);

    for (final vm in [hoverVm, cardVm]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.dark(),
          builder: (context, _) => MediaQuery(
            data: const MediaQueryData(disableAnimations: true),
            child: Material(
              color: Colors.transparent,
              child: Align(
                alignment: Alignment.topCenter,
                child: IslandSurface(
                  viewModel: vm,
                  standalone: true,
                  onOpenSession: (_) {},
                ),
              ),
            ),
          ),
          home: const SizedBox.shrink(),
        ),
      );
      await tester.pump(const Duration(milliseconds: 350));
      expect(tester.takeException(), isNull);
      expect(find.byType(ErrorWidget), findsNothing);
      expect(find.byType(QingyaSproutBadge), findsOneWidget);
    }
  });

  test('SettingsStore.save updates state synchronously before async prefs flush',
      () async {
    SharedPreferences.setMockInitialValues({
      'island_enabled': true,
      'island_sprout_enabled': true,
    });
    final prefs = await SharedPreferences.getInstance();
    final store = SettingsStore(prefs);
    expect(store.state.islandEnabled, isTrue);

    final pending = store.save(store.state.copyWith(islandEnabled: false));
    // 切换状态必须同步落入内存，保证开关首帧零卡顿响应。
    expect(store.state.islandEnabled, isFalse);
    await pending;
    expect(prefs.getBool('island_enabled'), isFalse);
  });

  testWidgets(
      'IslandSurface stays intact without sprout badge when sproutEnabled is false',
      (tester) async {
    final sessions = [
      _session(id: '1', agent: 'claude', state: SessionState.working),
    ];
    final hoverVm = IslandViewModel.fromSessions(
      sessions,
      phase: IslandPhase.hover,
      connected: true,
      onlineMachines: 2,
      workingSessions: 1,
      todayTokens: 6500000,
      todayEvents: 18,
      sproutEnabled: false,
    );
    final cardVm = hoverVm.copyWith(phase: IslandPhase.card, pinned: true);

    for (final vm in [hoverVm, cardVm]) {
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
                    viewModel: vm,
                    onOpenSession: (_) {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.takeException(), isNull);
      expect(find.byType(QingyaSproutBadge), findsNothing);
      expect(find.textContaining('Lv.'), findsNothing);
      expect(find.textContaining('2 在线'), findsOneWidget);
    }
  });
}
