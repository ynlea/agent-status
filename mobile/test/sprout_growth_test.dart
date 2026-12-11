import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/desktop/island_models.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/domain/sprout_growth.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/widgets/common/qingya_sprout.dart';

Session _session({
  String id = 's1',
  String agent = 'claude',
  SessionState state = SessionState.working,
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
  group('SproutGrowthState domain rules', () {
    test('mood prioritizes offline > confirm > working > done > idle', () {
      expect(
        SproutGrowthState.compute(
          connected: false,
          confirmCount: 2,
          workingCount: 1,
          doneCount: 1,
        ).mood,
        SproutMood.offline,
      );
      expect(
        SproutGrowthState.compute(
          connected: true,
          confirmCount: 1,
          workingCount: 3,
          doneCount: 2,
        ).mood,
        SproutMood.confirm,
      );
      expect(
        SproutGrowthState.compute(
          connected: true,
          confirmCount: 0,
          workingCount: 1,
          doneCount: 2,
        ).mood,
        SproutMood.working,
      );
      expect(
        SproutGrowthState.compute(
          connected: true,
          confirmCount: 0,
          workingCount: 0,
          doneCount: 1,
        ).mood,
        SproutMood.done,
      );
      expect(
        SproutGrowthState.compute(
          connected: true,
          confirmCount: 0,
          workingCount: 0,
          doneCount: 0,
        ).mood,
        SproutMood.idle,
      );
    });

    test('stages progress monotonically from seed to bloom', () {
      final seed = SproutGrowthState.compute(
        connected: true,
        confirmCount: 0,
        workingCount: 0,
        doneCount: 0,
        todayTokens: 0,
        todayEvents: 0,
      );
      expect(seed.stage, SproutStage.seed);
      expect(seed.stageProgress, 0.0);

      final germ = SproutGrowthState.compute(
        connected: true,
        confirmCount: 0,
        workingCount: 1,
        doneCount: 0,
        todayTokens: 800000,
        todayEvents: 6,
      );
      expect(germ.stage, SproutStage.germinate);
      expect(germ.stageProgress, greaterThan(0));

      final sprout = SproutGrowthState.compute(
        connected: true,
        confirmCount: 0,
        workingCount: 0,
        doneCount: 2,
        todayTokens: 4000000,
        todayEvents: 12,
      );
      expect(sprout.stage, SproutStage.sprout);

      final flourish = SproutGrowthState.compute(
        connected: true,
        confirmCount: 0,
        workingCount: 1,
        doneCount: 3,
        todayTokens: 20000000,
        todayEvents: 40,
      );
      expect(flourish.stage, SproutStage.flourish);

      final bloom = SproutGrowthState.compute(
        connected: true,
        confirmCount: 0,
        workingCount: 0,
        doneCount: 5,
        todayTokens: 60000000,
        todayEvents: 120,
      );
      expect(bloom.stage, SproutStage.bloom);
      expect(bloom.isMaxStage, isTrue);
      expect(bloom.stageProgress, 1.0);

      // 校验带明细的新加权等效产出计分（与后端公式一致：重度一天约 2200 分，缓存命中不再虚高）
      final heavyWeighted = SproutGrowthState.compute(
        connected: true,
        confirmCount: 0,
        workingCount: 1,
        doneCount: 25,
        todayMetrics: const UsageMetrics(
          inputTokens: 40000000,
          outputTokens: 3000000,
          reasoningTokens: 2000000,
          cacheWriteTokens: 100000000,
          cacheHitTokens: 1500000000,
          realUsage: 1643000000,
          eventCount: 1000,
        ),
      );
      expect(heavyWeighted.score, 2200);
      expect(sproutUnlockedDrawsFromScore(heavyWeighted.score), 3);
    });

    test('IslandViewModel derives sproutGrowth and respects sproutOverride', () {
      final vm = IslandViewModel.fromSessions(
        [_session(state: SessionState.confirm)],
        phase: IslandPhase.card,
        connected: true,
        todayTokens: 28000000,
        todayEvents: 40,
      );
      expect(vm.sproutGrowth.mood, SproutMood.confirm);
      expect(vm.sproutGrowth.stage, SproutStage.flourish);

      final override = SproutGrowthState.preview(
        stage: SproutStage.bloom,
        sessionState: SessionState.done,
      );
      final overridden = vm.copyWith(sproutOverride: override);
      expect(overridden.sproutGrowth.stage, SproutStage.bloom);
      expect(overridden.sproutGrowth.mood, SproutMood.done);
    });

    test('IslandAnnouncement preserves agentSlug across JSON round-trip', () {
      final ann = IslandAnnouncement.fromSession(_session(agent: 'antigravity'));
      expect(ann.agentSlug, 'antigravity');
      final decoded = IslandAnnouncement.fromJson(ann.toJson());
      expect(decoded.agentSlug, 'antigravity');
      expect(decoded.agentLabel, 'Antigravity');
    });
  });

  group('QingyaSproutBadge widget rendering', () {
    testWidgets('renders all 5 sprout stages and moods without error',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.dark(),
          home: Scaffold(
            body: Wrap(
              children: [
                for (final stage in SproutStage.values)
                  QingyaSproutBadge(
                    growth: SproutGrowthState.preview(
                      stage: stage,
                      sessionState: SessionState.working,
                    ),
                    size: 28,
                    animate: false,
                  ),
                QingyaSproutBadge(
                  growth: SproutGrowthState.preview(
                    stage: SproutStage.bloom,
                    sessionState: SessionState.confirm,
                  ),
                  size: 32,
                  dotColor: const Color(0xFF22BE8A),
                  animate: true,
                ),
                QingyaSproutBadge(
                  growth: SproutGrowthState.preview(
                    stage: SproutStage.seed,
                    sessionState: SessionState.idle,
                    connected: false,
                  ),
                  size: 24,
                  showBackdrop: false,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byType(QingyaSproutBadge), findsNWidgets(7));
    });
  });
}
