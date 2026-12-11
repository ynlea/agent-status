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
import 'package:qingya/ui/widgets/common/sprout_draw_ceremony.dart';
import 'package:qingya/ui/widgets/common/sprout_living_stage.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('All 48 watercolor sprout V3 PNG assets (incl. front rims & critters) are bundled and valid PNGs', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final files = <String>{
      for (final s in SproutStage.values) s.assetFileName,
      for (final v in SproutVariety.values) v.assetFileName,
      for (final p in SproutPot.values) p.assetFileName,
      for (final p in SproutPot.values) p.frontAssetFileName,
      for (final b in SproutBadgeKind.values) b.assetFileName,
      for (final prop in SproutPropKind.values) prop.fileName,
      for (final cr in SproutCritterKind.values) cr.fileName,
    };
    expect(files.length, 48);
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
        'showcase_slots': [
          {'day': '2026-12-06', 'draw_slot': 0, 'pot': 'terracotta'},
          {'day': '2026-12-07', 'draw_slot': 0, 'pot': 'celadon'},
        ],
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
          'id': 'terracotta',
          'required_blooms': 0,
          'unlocked': true,
          'equipped': false,
        },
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
    expect(snap.profile.showcaseSlots.length, 2);
    expect(snap.resolvedShowcaseEntries.length, 2);
    expect(snap.resolvedShowcaseEntries.first.specimen.day, '2026-12-06');
    expect(snap.resolvedShowcaseEntries.first.pot, SproutPot.terracotta);
    expect(snap.resolvedShowcaseEntries.last.pot, SproutPot.celadon);
    expect(snap.unlockedVarietyCount, 1);
    expect(snap.unlockedBadgeCount, 1);
  });

  test('15-draw dual-legendary pity, same-day anti-repeat, 3-draw tiers and epoch reset', () {
    // 第 15 抽（pityCount == 14）未解锁双传说时先出鎏金繁花
    final guaranteed = drawLotteryVariety(
      pityCount: 14,
      unlocked: const {},
      recentVarieties: const [SproutVariety.sunny, SproutVariety.dew],
      affinityTraits: const [],
      drawSlot: 1,
      nextUnitRandom: () => 0.01,
    );
    expect(guaranteed.variety, SproutVariety.golden);
    expect(guaranteed.isPity, isTrue);

    // 已解锁鎏金繁花时，第 15 抽保底必补齐极光星兰
    final guaranteedAurora = drawLotteryVariety(
      pityCount: 14,
      unlocked: const {SproutVariety.golden},
      recentVarieties: const [SproutVariety.sunny, SproutVariety.sakura],
      affinityTraits: const [],
      drawSlot: 2,
      nextUnitRandom: () => 0.01,
    );
    expect(guaranteedAurora.variety, SproutVariety.aurora);
    expect(guaranteedAurora.isPity, isTrue);

    // 已解锁极光星兰时，第 15 抽保底必补齐鎏金繁花
    final guaranteedGolden = drawLotteryVariety(
      pityCount: 14,
      unlocked: const {SproutVariety.aurora},
      recentVarieties: const [SproutVariety.sunny, SproutVariety.lotus],
      affinityTraits: const [],
      drawSlot: 3,
      nextUnitRandom: () => 0.99,
    );
    expect(guaranteedGolden.variety, SproutVariety.golden);
    expect(guaranteedGolden.isPity, isTrue);

    // 同日已抽出的非传说品种在同一天剩余抽次中屏蔽
    for (var i = 0; i < 40; i++) {
      final pick = drawLotteryVariety(
        pityCount: 2,
        unlocked: const {},
        recentVarieties: const [SproutVariety.sunny],
        sameDayUsed: const [SproutVariety.sakura, SproutVariety.dew],
        affinityTraits: const [],
        drawSlot: 3,
        nextUnitRandom: () => (i * 0.023) % 0.99,
      );
      expect(pick.variety, isNot(SproutVariety.sakura));
      expect(pick.variety, isNot(SproutVariety.dew));
    }

    // 验证 3 档门槛与 8 款花盆 slug
    expect(sproutUnlockedDrawsFromScore(149), 0);
    expect(sproutUnlockedDrawsFromScore(150), 1);
    expect(sproutUnlockedDrawsFromScore(500), 2);
    expect(sproutUnlockedDrawsFromScore(1200), 3);
    expect(SproutPot.values.length, 8);
    expect(SproutVariety.values.length, 12);
    expect(SproutPot.fromSlug('moss_stone'), SproutPot.mossStone);
    expect(SproutPot.mossStone.frontAssetFileName, 'pot_moss_stone_front.png');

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
          'score': 620,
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
    expect(clean.lottery.todayDrawsUnlocked, 2);
    expect(clean.lottery.todayDrawsRemaining, 2);
    expect(clean.lottery.pityCount, 0);
    expect(clean.lottery.pityTarget, 15);
    expect(clean.profile.equippedPot, SproutPot.terracotta);
  });

  testWidgets(
      'SproutGardenPage renders 3-draw tiers & 15-pity, chains ceremony draws and scrolls cleanly on 360px mobile with 1.25x text scale',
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
              disableAnimations: true,
            ),
            child: child!,
          ),
          home: const SproutGardenPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // 演示模式今日 620 分直接解锁 2/3 抽，呈现待抽取主舞台与 15 抽典藏保底进度
    expect(find.text('轻芽温室'), findsOneWidget);
    expect(find.text('今日花朵待抽取'), findsOneWidget);
    expect(find.text('典藏保底 0 / 15'), findsOneWidget);

    // 点击「抽取今日花朵」，弹出仪式揭晓卡，可直接连抽第 2 朵（1.2× 加成）
    final drawBtn = find.text('抽取今日花朵');
    expect(drawBtn, findsOneWidget);
    await tester.ensureVisible(drawBtn);
    await tester.pumpAndSettle();
    await tester.tap(drawBtn);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('第 1 / 3 朵'), findsOneWidget);
    expect(find.text('再抽第 2 朵 · 1.2×'), findsOneWidget);

    // 在仪式弹窗内直接连抽第 2 朵
    await tester.tap(find.text('再抽第 2 朵 · 1.2×'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('第 2 / 3 朵'), findsOneWidget);
    expect(find.text('稀有 1.2×'), findsOneWidget);
    expect(find.text('收入温室'), findsOneWidget);

    await tester.tap(find.text('收入温室'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('抽取今日花朵'), findsNothing);
    expect(find.text('今日 2/3 抽'), findsOneWidget);
    expect(find.text('已收录'), findsOneWidget);

    final mainScrollable = find
        .descendant(
          of: find.byType(ListView).first,
          matching: find.byType(Scrollable),
        )
        .first;

    // 向下滚动校验精选花架与今日花缘感应在 360px + 1.25x 字号下零溢出
    await tester.scrollUntilVisible(
      find.text('精选花架'),
      200,
      scrollable: mainScrollable,
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('精选花架'), findsOneWidget);

    // 切到「图鉴」顶栏页签：免滚直达全部 12 品种，支持点击查看标本详情
    await tester.tap(find.text('图鉴'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('品种图鉴'), findsOneWidget);
    expect(find.text('晴日青芽'), findsOneWidget);

    // 切到「装扮」顶栏页签：实时试穿预览 + 全部 8 款花器 + 里程碑徽章
    await tester.tap(find.text('装扮'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('实时试穿预览'), findsOneWidget);
    final dressingScroll = find
        .descendant(
          of: find.byType(ListView).first,
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.scrollUntilVisible(
      find.text('苔石微景'),
      200,
      scrollable: dressingScroll,
    );
    expect(find.text('素陶小盆'), findsOneWidget);
    expect(find.text('藤编花篮'), findsOneWidget);
    expect(find.text('黑曜石钵'), findsOneWidget);
    expect(find.text('月白瓷盏'), findsOneWidget);
    expect(find.text('青瓷茶盏'), findsOneWidget);
    expect(find.text('澄明琉璃'), findsOneWidget);
    expect(find.text('星穹浮台'), findsOneWidget);
    expect(find.text('苔石微景'), findsOneWidget);

    // 在装扮页内切到里程碑徽章
    final badgeTab = find.textContaining('里程碑徽章');
    await tester.ensureVisible(badgeTab);
    await tester.tap(badgeTab);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('初次破土'), findsOneWidget);
    expect(find.text('七日花期'), findsOneWidget);

    // 切到「日历」顶栏页签
    await tester.tap(find.text('日历'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('花圃日历'), findsOneWidget);
  });

  testWidgets(
      'SproutGardenPage desktop 4-tab workspace, custom shelf pot/order, almanac drawer and share card render with zero overflow',
      (tester) async {
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({
      'demo_mode': true,
    });
    final prefs = await SharedPreferences.getInstance();

    // 1. 中宽窗口（780x820）：四页签顶栏直达，零溢出
    tester.view.physicalSize = const Size(780, 820);
    tester.view.devicePixelRatio = 1.0;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
        ],
        child: MaterialApp(
          theme: QingyaTheme.dark(),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: true),
            child: child!,
          ),
          home: const SproutGardenPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('精选花架'), findsOneWidget);
    await tester.tap(find.text('日历'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('花圃日历'), findsOneWidget);

    // 2. 桌面宽屏（1280x860）：主屏免滚呈现主花窗、三抽轨、花缘感应、五槽展示架与指标带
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
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: true),
            child: child!,
          ),
          home: const SproutGardenPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('精选花架'), findsOneWidget);
    expect(find.text('今日花缘感应'), findsOneWidget);
    expect(find.text('天光·实时'), findsOneWidget);

    // 体验天光切换与微风互动
    await tester.tap(find.text('天光·实时'));
    await tester.pumpAndSettle();
    expect(find.text('晨光'), findsOneWidget);
    await tester.tap(find.text('微风'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // 连抽今日 2 朵花（同时解锁第 2 款花器「藤编花篮」）
    await tester.tap(find.text('抽取今日花朵'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('再抽第 2 朵 · 1.2×'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('收入温室'));
    await tester.pumpAndSettle();

    // 进入「管理陈列」并单独为第 1 个展示架槽位换上「藤编花篮」
    await tester.tap(find.text('管理陈列'));
    await tester.pumpAndSettle();
    expect(find.text('完成整理'), findsOneWidget);
    final potBtn = find.byIcon(Icons.palette_outlined).first;
    await tester.tap(potBtn);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('藤编花篮'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存花器'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('完成整理'));
    await tester.pumpAndSettle();
    expect(find.text('已自定义'), findsOneWidget);

    // 打开今日标本手记弹层并切换置顶
    await tester.tap(find.text('写手记'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('置顶花架'), findsOneWidget);
    await tester.tap(find.text('置顶花架'));
    await tester.pumpAndSettle();
    expect(find.text('取消置顶'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    // 切到「图鉴」页签，点击品种卡打开桌面右侧毛玻璃标本档案抽屉
    await tester.tap(find.text('图鉴'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('品种图鉴'), findsOneWidget);
    await tester.tap(find.text('极光星兰'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    // 点空白遮罩关闭抽屉
    await tester.tapAt(const Offset(100, 100));
    await tester.pumpAndSettle();

    // 切到「装扮」页签校验桌面双栏实时试穿间
    await tester.tap(find.text('装扮'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('温室试穿预览'), findsOneWidget);

    // 切到「日历」页签校验桌面双栏月历与右侧手记区
    await tester.tap(find.text('日历'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('花圃日历'), findsOneWidget);
    expect(find.text('保存手记'), findsOneWidget);

    // 打开温室标本分享卡弹窗校验
    await tester.tap(find.byTooltip('生成温室标本卡'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('轻芽温室 · 标本典藏卡'), findsOneWidget);
    expect(find.text('复制摘要'), findsOneWidget);
    expect(find.text('保存高清图卡'), findsOneWidget);
  });

  testWidgets(
      'QingyaGreenhouseWindowStage animates 3-layer potted sprout, interactive critter and mist care smoothly',
      (tester) async {
    var mistTriggered = false;
    var tapTriggered = false;
    var critterTriggered = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: QingyaTheme.light(),
        home: Scaffold(
          body: Center(
            child: QingyaGreenhouseWindowStage(
              stage: SproutStage.bloom,
              variety: SproutVariety.sakura,
              pot: SproutPot.glass,
              mood: SproutMood.working,
              hourOverride: 9,
              onTapPlant: () => tapTriggered = true,
              onMistPlant: () => mistTriggered = true,
              onTapCritter: () => critterTriggered = true,
            ),
          ),
        ),
      ),
    );
    // 让微风摇曳、粒子与小生灵循环推进半秒，确保无异常且正常渲染
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.takeException(), isNull);
    expect(find.byType(QingyaPottedSprout), findsOneWidget);
    expect(find.byType(QingyaCritterArt), findsOneWidget);

    await tester.tap(find.byType(QingyaPottedSprout));
    await tester.pump(const Duration(milliseconds: 250));
    expect(tapTriggered, isTrue);

    await tester.tap(find.byType(QingyaCritterArt));
    await tester.pump(const Duration(milliseconds: 250));
    expect(critterTriggered, isTrue);

    await tester.tap(find.byTooltip('轻喷水雾照料'));
    await tester.pump(const Duration(milliseconds: 350));
    expect(mistTriggered, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'SproutDrawCeremonyDialog plays 3-act botanical bloom animation smoothly and supports tap-to-skip',
      (tester) async {
    final demo = buildDemoSproutGarden();
    final res = SproutDrawResult(
      day: demo.today,
      drawSlot: 2,
      bonusMultiplier: 1.2,
      drawsUsedToday: 2,
      drawsUnlockedToday: 3,
      maxDrawsPerDay: 3,
      variety: SproutVariety.aurora,
      isNewVariety: true,
      isPity: true,
      pityCount: 0,
      pityTarget: 15,
      garden: demo,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: QingyaTheme.dark(),
        home: Scaffold(
          body: SproutDrawCeremonyDialog(
            initialResult: res,
            pot: SproutPot.astral,
          ),
        ),
      ),
    );
    // 第一幕：凝露蓄光阶段呈现星轨文案与轻点跳过提示
    await tester.pump(const Duration(milliseconds: 260));
    expect(tester.takeException(), isNull);
    expect(find.text('轻点跳过'), findsOneWidget);

    // 第二幕：破壳绽放峰值阶段（花瓣与星芒粒子飞散）
    await tester.pump(const Duration(milliseconds: 700));
    expect(tester.takeException(), isNull);

    // 第三幕：芳名揭晓 + 柔和余韵动画
    await tester.pump(const Duration(milliseconds: 1100));
    expect(tester.takeException(), isNull);
    expect(find.text('极光星兰'), findsOneWidget);
    expect(find.text('第 2 / 3 朵'), findsOneWidget);
    expect(find.text('稀有 1.2×'), findsOneWidget);
    expect(find.text('典藏保底达成'), findsOneWidget);
    expect(find.text('收入温室'), findsOneWidget);
  });
}
