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
  test('All 124 watercolor sprout V7 game-space PNG assets (incl. 6-frame alternating walking cat, ornate table, side multi-tier shelves, gacha banners, quest/ticket props & UI skins) are bundled and valid PNGs', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final files = <String>{
      for (final s in SproutStage.values) s.assetFileName,
      for (final v in SproutVariety.values) v.assetFileName,
      for (final p in SproutPot.values) p.assetFileName,
      for (final p in SproutPot.values) p.frontAssetFileName,
      for (final b in SproutBadgeKind.values) b.assetFileName,
      for (final prop in SproutPropKind.values) prop.fileName,
      for (final cr in SproutCritterKind.values) cr.fileName,
      for (final bg in SproutSceneBackdrop.values) bg.fileName,
      for (final f in SproutSceneFurniture.values) f.fileName,
      for (final d in SproutSceneDecor.values) d.fileName,
      for (final ui in SproutGameUiSkin.values) ui.fileName,
      for (final ban in SproutGachaBanner.values) ban.fileName,
    };
    expect(files.length, 124);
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

    // 验证 3 档门槛与 13 款花盆 / 32 种花卉 / 13 枚徽章
    expect(sproutUnlockedDrawsFromScore(149), 0);
    expect(sproutUnlockedDrawsFromScore(150), 1);
    expect(sproutUnlockedDrawsFromScore(500), 2);
    expect(sproutUnlockedDrawsFromScore(1200), 3);
    expect(SproutPot.values.length, 13);
    expect(SproutVariety.values.length, 32);
    expect(SproutBadgeKind.values.length, 13);
    expect(SproutPot.fromSlug('moss_stone'), SproutPot.mossStone);
    expect(SproutPot.mossStone.frontAssetFileName, 'pot_moss_stone_front.png');
    expect(SproutPot.fromSlug('cn_zisha'), SproutPot.cnZisha);
    expect(SproutPot.cnCloisonne.frontAssetFileName, 'pot_cn_cloisonne_front.png');
    expect(SproutVariety.fromSlug('cn_peony'), SproutVariety.cnPeony);
    expect(SproutBadgeKind.fromSlug('cn_top_ten'), SproutBadgeKind.cnTopTen);

    // 验证中国传统花独立主题池抽花与保底顺序（朱梅 -> 牡丹 -> 琼花）
    for (var i = 0; i < 40; i++) {
      final cnPick = drawLotteryVariety(
        pityCount: 2,
        unlocked: const {},
        recentVarieties: const [],
        affinityTraits: const [],
        drawSlot: 1,
        pool: SproutDrawPool.cnTraditional,
        nextUnitRandom: () => (i * 0.023) % 0.99,
      );
      expect(cnPick.variety.theme, SproutTheme.cnTraditional);
    }
    final cnPity1 = drawLotteryVariety(
      pityCount: 14,
      unlocked: const {},
      recentVarieties: const [],
      affinityTraits: const [],
      pool: SproutDrawPool.cnTraditional,
      nextUnitRandom: () => 0.1,
    );
    expect(cnPity1.variety, SproutVariety.cnPlum);
    expect(cnPity1.isPity, isTrue);
    final cnPity2 = drawLotteryVariety(
      pityCount: 14,
      unlocked: const {SproutVariety.cnPlum},
      recentVarieties: const [],
      affinityTraits: const [],
      pool: SproutDrawPool.cnTraditional,
      nextUnitRandom: () => 0.1,
    );
    expect(cnPity2.variety, SproutVariety.cnPeony);
    final cnPity3 = drawLotteryVariety(
      pityCount: 14,
      unlocked: const {SproutVariety.cnPlum, SproutVariety.cnPeony},
      recentVarieties: const [],
      affinityTraits: const [],
      pool: SproutDrawPool.cnTraditional,
      nextUnitRandom: () => 0.1,
    );
    expect(cnPity3.variety, SproutVariety.cnQionghua);

    // 验证 5 款传统花盆按本主题收录种数（2/6/10/15/20）解锁与 5 枚传统雅集徽章
    final cnDays = <Map<String, dynamic>>[];
    final cnDraws = <String, List<SproutDayDraw>>{};
    for (var i = 0; i < kCnTraditionalAllVarieties.length; i++) {
      final day = '2026-11-${(i + 1).toString().padLeft(2, '0')}';
      cnDays.add({'day': day, 'score': 200, 'stage': 'bloom'});
      cnDraws[day] = [
        SproutDayDraw(
          day: day,
          slot: 1,
          variety: kCnTraditionalAllVarieties[i],
          drawnAt: '${day}T10:00:00Z',
        ),
      ];
    }
    final cnSeed = SproutGardenSnapshot.fromJson({
      'today': '2026-11-20',
      'window_days': 30,
      'summary': <String, dynamic>{},
      'profile': {'equipped_pot': 'cn_cloisonne', 'draw_pool': 'cn_traditional'},
      'today_forecast': <String, dynamic>{},
      'days': cnDays,
      'almanac': const [],
      'pots': const [],
      'badges': const [],
    });
    final cnEval = evaluateLocalLotteryEpoch(
      cnSeed,
      sinceDay: '2026-11-01',
      existingDraws: cnDraws,
    ).garden;
    for (final p in [
      SproutPot.cnZisha,
      SproutPot.cnGeyao,
      SproutPot.cnJunyao,
      SproutPot.cnTihong,
      SproutPot.cnCloisonne,
    ]) {
      final st = cnEval.pots.firstWhere((e) => e.pot == p);
      expect(st.unlocked, isTrue, reason: '${p.slug} should unlock at 20 CN varieties');
      expect(st.isThemeVarietyUnlock, isTrue);
    }
    for (final b in [
      SproutBadgeKind.cnGentlemen,
      SproutBadgeKind.cnYutang,
      SproutBadgeKind.cnTopTen,
      SproutBadgeKind.cnTwelveGods,
      SproutBadgeKind.cnFullAlmanac,
    ]) {
      final bs = cnEval.badges.firstWhere((e) => e.badge == b);
      expect(bs.unlocked, isTrue, reason: '${b.slug} should unlock at 20 CN varieties');
    }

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
      'SproutGardenPage V5 daily quests, ticket saving, gacha poster hall (1-pull & 5-pull), walking cat and 360px 1.25x mobile layout work with zero overflow',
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
              padding: const EdgeInsets.only(top: 44, bottom: 34),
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

    // 演示模式手机竖屏全屏温室（零溢出、含刘海与底部安全区）：顶栏、挂墙花架、桌牌、底部操作坞
    expect(find.text('轻芽温室'), findsOneWidget);
    expect(find.text('保底 0 / 15'), findsOneWidget);
    expect(find.text('管理花架'), findsOneWidget);
    expect(find.text('祈愿抽花'), findsOneWidget);
    expect(find.text('任务'), findsOneWidget);

    // 手机端点击挂墙花架「管理花架」弹出独立换花换盆窗（5 槽竖排不截断）
    await tester.tap(find.text('管理花架'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('精选花架摆位'), findsOneWidget);
    expect(find.text('左·上'), findsOneWidget);
    expect(find.text('右·中'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭花架摆位'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // 点击右下角熟睡橘猫：跳出藤篮（留下空篮）并在花房醒来
    await tester.tap(find.byTooltip('轻点唤醒温室橘猫在花房散步'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('橘猫'), findsOneWidget);
    expect(find.byTooltip('轻拍藤篮唤橘猫回来休息'), findsOneWidget);

    // 打开「任务」手账页，领取「温室晨间巡礼」(+1 券) 与「晨露浇灌」(+1 券)
    await tester.tap(find.text('任务'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('每日任务 · 攒券抽花'), findsOneWidget);
    expect(find.text('温室晨间巡礼'), findsOneWidget);
    await tester.tap(find.text('领取 +1').first);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('已领取'), findsWidgets);

    // 从任务页直接点「去抽卡」进入祈愿花亭海报大厅
    await tester.tap(find.text('去抽卡'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('轻芽祈愿花亭'), findsOneWidget);
    expect(find.text('中国传统名花'), findsWidgets);
    expect(find.text('轻芽经典花房'), findsWidgets);

    // 切到中国传统名花池并先来一次单抽，再做一次五连抽！
    await tester.tap(find.text('中国传统名花').first);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('单抽 ×1'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('收入温室'), findsOneWidget);
    await tester.tap(find.text('收入温室'));
    await tester.pumpAndSettle();

    // 剩余 5 抽（demo 初始 2 免费 + 3 券 + 任务 1 券 - 1 单抽 = 5 抽），直接五连抽！
    await tester.tap(find.text('五连抽 ×5'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('5 连祈愿收获'), findsOneWidget);
    await tester.tap(find.text('全部收入温室'));
    await tester.pumpAndSettle();

    // 关闭祈愿花亭回到温室主舞台
    await tester.tap(find.byTooltip('离开祈愿花亭'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('轻芽祈愿花亭'), findsNothing);
  });

  testWidgets(
      'SproutGardenPage V5 desktop botanical book directory, bookmark tabs, paginated almanac, side shelves and share card render cleanly',
      (tester) async {
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({
      'demo_mode': true,
    });
    final prefs = await SharedPreferences.getInstance();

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
    expect(find.text('管理花架'), findsOneWidget);
    expect(find.text('天光'), findsOneWidget);

    // 顶栏右移黄铜圆章天光切换、风铃微风、喷壶喷雾与唤醒橘猫
    await tester.tap(find.text('天光'));
    await tester.pumpAndSettle();
    expect(find.text('晨光'), findsOneWidget);
    await tester.tap(find.text('微风'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('喷雾'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(find.byTooltip('轻点唤醒温室橘猫在花房散步'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('轻拍藤篮唤橘猫回来休息'), findsOneWidget);

    // 点击顶栏丝带打开皮革手账「目录」双页书
    await tester.tap(find.text('轻芽温室'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('手账章节目录'), findsOneWidget);
    expect(find.text('贰 · 温室品种图鉴'), findsOneWidget);

    // 从目录点进「品种图鉴」并验证双页翻页（上一页 / 下一页）
    await tester.tap(find.text('贰 · 温室品种图鉴'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('温室品种图鉴'), findsOneWidget);
    expect(find.text('下一页 ›'), findsOneWidget);
    await tester.tap(find.text('下一页 ›'));
    await tester.pumpAndSettle();
    expect(find.textContaining('第 2 /'), findsOneWidget);

    // 点击书缘实体书签切到「装扮」章
    await tester.tap(find.text('装扮').last);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('器物实时试穿窗'), findsOneWidget);

    // 切到「日历」章校验左页月历 + 右页手记区
    await tester.tap(find.text('日历').last);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('花圃手账日历'), findsOneWidget);
    expect(find.text('保存手记'), findsOneWidget);

    // 点击右上角火漆印章合上手账（花架管理已独立移至外部实景花架弹窗）
    await tester.tap(find.byTooltip('合上温室手账'));
    await tester.pumpAndSettle();
    expect(find.text('花圃手账日历'), findsNothing);

    // 直接点击温室外部花架上的「管理花架」弹出独立换花换盆窗，并校验选花卉与换花盆切换
    await tester.tap(find.text('管理花架'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('精选花架摆位'), findsOneWidget);
    expect(find.textContaining('选花卉 ('), findsOneWidget);
    expect(find.textContaining('换花盆 ('), findsOneWidget);
    await tester.tap(find.textContaining('换花盆 ('));
    await tester.pumpAndSettle();
    expect(find.text('跟随主花器'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭花架摆位'));
    await tester.pumpAndSettle();
    expect(find.text('精选花架摆位'), findsNothing);

    // 打开温室标本分享卡弹窗校验
    await tester.tap(find.bySemanticsLabel('生成温室标本卡'));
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

  testWidgets(
      'Traditional Chinese Flowers pool switching, almanac theme filter, and dressing pot/badge filter work cleanly',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    SharedPreferences.setMockInitialValues({'demo_mode': true});
    final prefs = await SharedPreferences.getInstance();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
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

    // 1. 打开「祈愿抽花」大厅并切换抽花池到「中国传统名花」，校验风格化卡池花单
    await tester.tap(find.text('祈愿抽花'));
    await tester.pumpAndSettle();
    expect(find.text('轻芽祈愿花亭'), findsOneWidget);
    await tester.tap(find.text('中国传统名花').first);
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('卡池花单'));
    await tester.pumpAndSettle();
    expect(find.text('中国传统名花 · 花谱'), findsOneWidget);
    await tester.tap(find.text('返回海报'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(find.byTooltip('离开祈愿花亭'));
    await tester.pumpAndSettle();

    // 2. 翻开图鉴并筛选「中国传统花」，校验分页展示与品种收录
    await tester.tap(find.text('图鉴'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('中国传统花'));
    await tester.pumpAndSettle();
    expect(find.text('金腰迎春'), findsOneWidget);
    await tester.tap(find.text('下一页 ›'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('下一页 ›'));
    await tester.pumpAndSettle();
    expect(find.text('国色牡丹'), findsOneWidget);
    expect(find.text('广陵琼花'), findsOneWidget);

    // 3. 点右侧书签切到「装扮」并筛选「中国传统器物」，校验 5 款传统花盆与 5 枚传统雅集徽章
    await tester.tap(find.text('装扮').last);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('中国传统器物'));
    await tester.pumpAndSettle();
    expect(find.text('宜兴紫砂盆'), findsOneWidget);
    expect(find.text('哥窑海棠盆'), findsOneWidget);
    expect(find.text('钧窑玫瑰紫盆'), findsOneWidget);
    expect(find.text('剔红雕漆盆'), findsOneWidget);
    expect(find.text('景泰蓝珐琅盆'), findsOneWidget);

    await tester.tap(find.textContaining('荣誉徽章'));
    await tester.pumpAndSettle();
    expect(find.text('岁寒君子风'), findsOneWidget);
    expect(find.text('玉堂春富贵'), findsOneWidget);
    expect(find.text('十大名花谱'), findsOneWidget);
    expect(find.text('十二花神令'), findsOneWidget);
    expect(find.text('锦绣花朝主'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
