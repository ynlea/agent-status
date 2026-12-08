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
        'traits': [
          {
            'variety': 'moonlight',
            'label_zh': '月光夜芽',
            'current_text': '深夜 42% / 35%',
            'ratio': 1.0,
            'qualified': true,
          },
          {
            'variety': 'frost',
            'label_zh': '霜晶灵芽',
            'current_text': '缓存 78% / 75%',
            'ratio': 0.92,
            'qualified': false,
          },
        ],
      },
      'days': [
        {
          'day': '2026-12-06',
          'score': 290,
          'stage': 'bloom',
          'variety': 'sunny',
          'real_usage': 42000000,
          'event_count': 30,
          'session_count': 2,
          'machine_count': 1,
          'agent_count': 1,
          'harvested_at': '2026-12-06T12:00:00Z',
          'pinned': false,
        },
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
          'pinned': true,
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
    expect(snap.todaySpecimen?.isPinned, isTrue);
    expect(snap.todayForecast.traits.length, 2);
    expect(snap.todayForecast.traits.first.qualified, isTrue);
    expect(snap.showcaseSpecimens.first.day, '2026-12-07');
    expect(snap.unlockedVarietyCount, 1);
    expect(snap.unlockedBadgeCount, 1);
  });

  test('10-draw legendary pity guarantees golden bloom and epoch filters old history', () {
    // 第 10 抽（pityCount == 9）必定触发传说鎏金繁花且标记 isPity
    final guaranteed = drawLotteryVariety(
      pityCount: 9,
      unlocked: const {},
      recentVarieties: const [SproutVariety.sunny, SproutVariety.dew],
      affinityTraits: const [],
      nextUnitRandom: () => 0.01,
    );
    expect(guaranteed.variety, SproutVariety.golden);
    expect(guaranteed.isPity, isTrue);

    // 起算日之前的旧历史花朵会被清理为空白种子，仅保留起算日及之后记录
    final raw = SproutGardenSnapshot.fromJson({
      'today': '2026-12-08',
      'window_days': 2,
      'summary': {'total_blooms': 50},
      'profile': {'equipped_pot': 'astral'},
      'today_forecast': <String, dynamic>{},
      'days': [
        {
          'day': '2026-12-07',
          'score': 620,
          'stage': 'bloom',
          'variety': 'golden',
        },
        {
          'day': '2026-12-08',
          'score': 280,
          'stage': 'bloom',
          'variety': 'golden',
        },
      ],
      'almanac': const [],
      'pots': const [],
      'badges': const [],
    });
    final clean = evaluateLocalLotteryEpoch(
      raw,
      sinceDay: '2026-12-08',
      existingDraws: const {},
    ).garden;
    expect(clean.summary.totalBlooms, 0);
    expect(clean.days.first.score, 0);
    expect(clean.days.first.isBloom, isFalse);
    expect(clean.todaySpecimen?.drawPending, isTrue);
    expect(clean.lottery.canDrawToday, isTrue);
    expect(clean.lottery.pityCount, 0);
    expect(clean.lottery.pityTarget, 10);
    expect(clean.profile.equippedPot, SproutPot.terracotta);
  });

  testWidgets(
      'SproutGardenPage renders daily draw & pity, reveals drawn flower and scrolls cleanly on 360px mobile with 1.25x text scale',
      (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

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
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(1.25),
            ),
            child: child!,
          ),
          home: const SproutGardenPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // 初始从今日全新起算，呈现待抽取主舞台与 10 抽典藏保底进度
    expect(find.text('轻芽温室'), findsOneWidget);
    expect(find.text('今日花朵待抽取'), findsOneWidget);
    expect(find.text('典藏保底 0 / 10'), findsOneWidget);

    // 点击「抽取今日花朵」，弹出揭晓卡片并收入温室
    final drawBtn = find.text('抽取今日花朵');
    expect(drawBtn, findsOneWidget);
    await tester.ensureVisible(drawBtn);
    await tester.pumpAndSettle();
    await tester.tap(drawBtn);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('新解锁品种'), findsOneWidget);
    expect(find.text('收入温室'), findsOneWidget);

    await tester.tap(find.text('收入温室'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('抽取今日花朵'), findsNothing);
    expect(find.text('已收录'), findsOneWidget);

    final mainScrollable = find
        .descendant(
          of: find.byType(ListView).first,
          matching: find.byType(Scrollable),
        )
        .first;

    // 向下滚动校验精选花架与花圃日历在 360px + 1.25x 字号下零溢出
    await tester.scrollUntilVisible(
      find.text('精选花架'),
      200,
      scrollable: mainScrollable,
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('精选花架'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('花圃日历'),
      220,
      scrollable: mainScrollable,
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('花圃日历'), findsOneWidget);

    final badgeTab = find.textContaining('里程碑徽章');
    await tester.scrollUntilVisible(badgeTab, 240, scrollable: mainScrollable);
    await tester.pumpAndSettle();

    // 切换到里程碑徽章页签
    await tester.tap(badgeTab);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.scrollUntilVisible(
      find.text('初次破土'),
      200,
      scrollable: mainScrollable,
    );
    expect(find.text('初次破土'), findsOneWidget);
    expect(find.text('七日花期'), findsOneWidget);

    // 切换到花器装扮页签并校验 4 款花盆
    final potTab = find.textContaining('花器装扮');
    await tester.ensureVisible(potTab);
    await tester.tap(potTab);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.scrollUntilVisible(
      find.text('星穹浮台'),
      200,
      scrollable: mainScrollable,
    );
    expect(find.text('素陶小盆'), findsOneWidget);
    expect(find.text('黑曜石钵'), findsOneWidget);
    expect(find.text('青瓷茶盏'), findsOneWidget);
    expect(find.text('星穹浮台'), findsOneWidget);
  });

  testWidgets(
      'SproutGardenPage desktop split layout, medium window and share card dialog render with zero overflow',
      (tester) async {
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({
      'demo_mode': true,
    });
    final prefs = await SharedPreferences.getInstance();

    // 1. 中宽窗口（780x820）：单列舒展排布，全程滚动零溢出
    tester.view.physicalSize = const Size(780, 820);
    tester.view.devicePixelRatio = 1.0;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
        ],
        child: MaterialApp(
          theme: QingyaTheme.dark(),
          home: const SproutGardenPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('精选花架'), findsOneWidget);
    final mediumScroll = find
        .descendant(
          of: find.byType(ListView).first,
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.scrollUntilVisible(
      find.text('花圃日历'),
      220,
      scrollable: mediumScroll,
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('花圃日历'), findsOneWidget);

    // 2. 桌面宽屏（1280x860）：双栏首屏同时呈现主舞台、精选花架与紧凑花圃日历
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
        ],
        child: MaterialApp(
          key: const ValueKey('desktop-1280'),
          theme: QingyaTheme.dark(),
          home: const SproutGardenPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('精选花架'), findsOneWidget);
    expect(find.text('花圃日历'), findsOneWidget);

    // 抽取今日花朵后，打开标本详情弹层并切换花架置顶
    await tester.tap(find.text('抽取今日花朵'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('收入温室'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('写手记'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('置顶花架'), findsOneWidget);
    await tester.tap(find.text('置顶花架'));
    await tester.pumpAndSettle();
    expect(find.text('取消置顶'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    // 打开温室标本分享卡弹窗校验
    await tester.tap(find.byTooltip('生成温室标本卡'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('轻芽温室 · 标本典藏卡'), findsOneWidget);
    expect(find.text('复制摘要'), findsOneWidget);
    expect(find.text('保存高清图卡'), findsOneWidget);
  });
}
