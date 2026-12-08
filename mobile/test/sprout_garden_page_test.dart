import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/domain/sprout_garden.dart';
import 'package:qingya/domain/sprout_growth.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/pages/sprout_garden_page.dart';
import 'package:qingya/ui/widgets/common/sprout_art.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('All 28 watercolor sprout PNG assets are bundled and valid PNGs', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final files = <String>{
      for (final s in SproutStage.values) s.assetFileName,
      for (final v in SproutVariety.values) v.assetFileName,
      for (final p in SproutPot.values) p.assetFileName,
      for (final b in SproutBadgeKind.values) b.assetFileName,
      for (final prop in SproutPropKind.values) prop.fileName,
    };
    expect(files.length, 28);
    for (final name in files) {
      final data = await rootBundle.load('assets/sprout/$name');
      final bytes = data.buffer.asUint8List();
      expect(bytes.length, greaterThan(1000), reason: '$name should be non-empty');
      // PNG magic header: 89 50 4E 47
      expect(bytes.sublist(0, 4), [0x89, 0x50, 0x4E, 0x47], reason: '$name must be PNG');
    }
  });
  test('SproutGardenSnapshot parses backend JSON contract accurately', () {
    final json = <String, dynamic>{
      'today': '2026-12-07',
      'window_days': 90,
      'summary': {
        'total_blooms': 16,
        'total_active_days': 28,
        'total_score': 5600,
        'current_streak': 7,
        'longest_streak': 10,
        'best_day_score': 540,
        'best_day': '2026-12-03',
        'tree_level': 3,
        'tree_title': '温室主理人',
        'next_level_blooms': 30,
      },
      'profile': {
        'equipped_pot': 'celadon',
        'featured_badge': 'streak_7',
        'updated_at': '2026-12-07T10:00:00Z',
      },
      'today_forecast': {
        'candidate_variety': 'moonlight',
        'qualifying_varieties': ['moonlight'],
        'hint_zh': '再添 40 分满级，今日有望开出新品种「月光夜芽」',
      },
      'days': [
        {
          'day': '2026-12-07',
          'score': 310,
          'stage': 'bloom',
          'variety': 'moonlight',
          'traits': ['twin'],
          'real_usage': 56000000,
          'event_count': 42,
          'session_count': 3,
          'cache_hit_rate': 0.78,
          'machine_count': 2,
          'agent_count': 2,
          'top_agent': 'claude',
          'top_project': 'agent-status',
          'is_record': false,
          'note': '深夜攻坚完成',
          'harvested_at': '2026-12-07T15:00:00Z',
        },
      ],
      'almanac': [
        {
          'id': 'moonlight',
          'unlocked': true,
          'count': 2,
          'first_day': '2026-12-01',
          'last_day': '2026-12-07',
        },
      ],
      'pots': [
        {
          'id': 'celadon',
          'required_blooms': 15,
          'unlocked': true,
          'equipped': true,
        },
      ],
      'badges': [
        {
          'id': 'streak_7',
          'unlocked': true,
          'progress': 7,
          'target': 7,
          'unlocked_day': '2026-12-07',
          'featured': true,
        },
      ],
    };

    final snap = SproutGardenSnapshot.fromJson(json);
    expect(snap.today, '2026-12-07');
    expect(snap.summary.treeLevel, 3);
    expect(snap.profile.equippedPot, SproutPot.celadon);
    expect(snap.profile.featuredBadge, SproutBadgeKind.streak7);
    expect(snap.todaySpecimen?.variety, SproutVariety.moonlight);
    expect(snap.todaySpecimen?.traits, [SproutVariety.twin]);
    expect(snap.todaySpecimen?.isHarvested, isTrue);
    expect(snap.unlockedVarietyCount, 1);
    expect(snap.unlockedBadgeCount, 1);
  });

  testWidgets('SproutGardenPage renders calendar, almanac, badges and pots in demo mode',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      'demo_mode': true,
    });
    final prefs = await SharedPreferences.getInstance();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
        ],
        child: MaterialApp(
          theme: QingyaTheme.light(),
          home: const SproutGardenPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('轻芽温室'), findsOneWidget);
    expect(find.text('花圃日历'), findsOneWidget);
    expect(find.text('双生连理芽'), findsWidgets);

    final listView = find.byType(Scrollable).first;
    final badgeTab = find.textContaining('里程碑徽章');
    await tester.scrollUntilVisible(badgeTab, 240, scrollable: listView);
    await tester.pumpAndSettle();

    // 切换到里程碑徽章页签
    await tester.tap(badgeTab);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('初次破土'), 200, scrollable: listView);
    expect(find.text('初次破土'), findsOneWidget);
    expect(find.text('七日花期'), findsOneWidget);

    // 切换到花器装扮页签并校验 4 款花盆
    final potTab = find.textContaining('花器装扮');
    await tester.ensureVisible(potTab);
    await tester.tap(potTab);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('星穹浮台'), 200, scrollable: listView);
    expect(find.text('素陶小盆'), findsOneWidget);
    expect(find.text('黑曜石钵'), findsOneWidget);
    expect(find.text('青瓷茶盏'), findsOneWidget);
    expect(find.text('星穹浮台'), findsOneWidget);
  });
}
