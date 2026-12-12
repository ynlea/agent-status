import 'dart:math' as math;

import 'sprout_growth.dart';

/// 传说典藏（鎏金繁花 / 极光星兰）保底抽数。
const int kSproutLotteryPityTarget = 15;

/// 精选展示架最大槽位数（支持自由排序与单盆独立花器）。
const int kSproutMaxShowcaseSlots = 5;

/// 单日最多可保存的抽花记录上限（兼容花种券攒抽与五连抽）。
const int kSproutMaxStoredDrawsPerDay = 200;

const List<SproutVariety> kSproutLegendaryPool = [
  SproutVariety.golden,
  SproutVariety.aurora,
  SproutVariety.cnPlum,
  SproutVariety.cnPeony,
  SproutVariety.cnQionghua,
];

List<SproutVariety> sproutLegendariesForPool(SproutDrawPool pool) => [
      for (final v in kSproutLegendaryPool)
        if (pool.containsVariety(v)) v,
    ];

const List<SproutVariety> kCnGentlemenVarieties = [
  SproutVariety.cnPlum,
  SproutVariety.cnOrchid,
  SproutVariety.cnChrysanthemum,
  SproutVariety.cnWintersweet,
];

const List<SproutVariety> kCnYutangVarieties = [
  SproutVariety.cnYingchun,
  SproutVariety.cnBegonia,
  SproutVariety.cnMagnolia,
  SproutVariety.cnOsmanthus,
  SproutVariety.cnPeony,
];

const List<SproutVariety> kCnTopTenVarieties = [
  SproutVariety.cnPlum,
  SproutVariety.cnPeony,
  SproutVariety.cnChrysanthemum,
  SproutVariety.cnOrchid,
  SproutVariety.cnChinarose,
  SproutVariety.cnAzalea,
  SproutVariety.cnCamellia,
  SproutVariety.cnRedLotus,
  SproutVariety.cnOsmanthus,
  SproutVariety.cnNarcissus,
];

const List<SproutVariety> kCnTwelveGodsVarieties = [
  SproutVariety.cnPlum,
  SproutVariety.cnApricot,
  SproutVariety.cnPeach,
  SproutVariety.cnPeony,
  SproutVariety.cnPomegranate,
  SproutVariety.cnRedLotus,
  SproutVariety.cnOrchid,
  SproutVariety.cnOsmanthus,
  SproutVariety.cnChrysanthemum,
  SproutVariety.cnHibiscus,
  SproutVariety.cnChinarose,
  SproutVariety.cnWintersweet,
];

final List<SproutVariety> kCnTraditionalAllVarieties = List<SproutVariety>.unmodifiable(
  SproutVariety.values.where((v) => v.theme == SproutTheme.cnTraditional),
);

/// 精选展示架上的单个自定义槽位配置（双端同步）。
class SproutShowcaseSlot {
  const SproutShowcaseSlot({
    required this.day,
    this.drawSlot = 0,
    this.pot,
  });

  final String day;
  final int drawSlot;
  final SproutPot? pot;

  String get identityKey => '$day#$drawSlot';

  SproutShowcaseSlot copyWith({
    String? day,
    int? drawSlot,
    SproutPot? pot,
    bool clearPot = false,
  }) {
    return SproutShowcaseSlot(
      day: day ?? this.day,
      drawSlot: drawSlot ?? this.drawSlot,
      pot: clearPot ? null : (pot ?? this.pot),
    );
  }

  Map<String, dynamic> toJson() => {
        'day': day,
        if (drawSlot > 0) 'draw_slot': drawSlot,
        if (pot != null) 'pot': pot!.slug,
      };

  factory SproutShowcaseSlot.fromJson(Map<String, dynamic> json) {
    final rawPot = '${json['pot'] ?? ''}'.trim();
    final parsedSlot = _asInt(json['draw_slot']);
    return SproutShowcaseSlot(
      day: '${json['day'] ?? ''}'.trim(),
      drawSlot: parsedSlot.clamp(0, kSproutMaxStoredDrawsPerDay),
      pot: rawPot.isEmpty ? null : SproutPot.fromSlug(rawPot),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SproutShowcaseSlot &&
          other.day == day &&
          other.drawSlot == drawSlot &&
          other.pot == pot;

  @override
  int get hashCode => Object.hash(day, drawSlot, pot);
}

/// 精选展示架解析后的单盆展示项（含具体品种与独立花盆）。
class SproutShowcaseEntry {
  const SproutShowcaseEntry({
    required this.specimen,
    required this.variety,
    required this.drawSlot,
    required this.pot,
    this.customPot,
    this.isCustomSlot = false,
  });

  final SproutDaySpecimen specimen;
  final SproutVariety variety;
  final int drawSlot;
  final SproutPot pot;
  final SproutPot? customPot;
  final bool isCustomSlot;

  SproutShowcaseSlot toSlot() => SproutShowcaseSlot(
        day: specimen.day,
        drawSlot: drawSlot,
        pot: customPot,
      );
}

/// 温室长期汇总与树龄等级。
class SproutGardenSummary {
  const SproutGardenSummary({
    required this.totalBlooms,
    required this.totalActiveDays,
    required this.totalScore,
    required this.currentStreak,
    required this.longestStreak,
    required this.bestDayScore,
    required this.bestDay,
    required this.treeLevel,
    required this.treeTitle,
    required this.nextLevelBlooms,
  });

  final int totalBlooms;
  final int totalActiveDays;
  final int totalScore;
  final int currentStreak;
  final int longestStreak;
  final int bestDayScore;
  final String bestDay;
  final int treeLevel;
  final String treeTitle;
  final int nextLevelBlooms;

  double get treeProgress {
    if (nextLevelBlooms <= 0) return 1.0;
    final prev = switch (treeLevel) {
      1 => 0,
      2 => 5,
      3 => 15,
      4 => 30,
      5 => 60,
      _ => 100,
    };
    final span = (nextLevelBlooms - prev).clamp(1, 1000);
    return ((totalBlooms - prev) / span).clamp(0.0, 1.0);
  }

  factory SproutGardenSummary.fromJson(Map<String, dynamic> json) {
    return SproutGardenSummary(
      totalBlooms: _asInt(json['total_blooms']),
      totalActiveDays: _asInt(json['total_active_days']),
      totalScore: _asInt(json['total_score']),
      currentStreak: _asInt(json['current_streak']),
      longestStreak: _asInt(json['longest_streak']),
      bestDayScore: _asInt(json['best_day_score']),
      bestDay: '${json['best_day'] ?? ''}',
      treeLevel: _asInt(json['tree_level'], fallback: 1),
      treeTitle: '${json['tree_title'] ?? '萌芽见习'}',
      nextLevelBlooms: _asInt(json['next_level_blooms']),
    );
  }
}

/// 服务端双端同步的装扮、主题抽花池、展示架槽位、攒存花种券与起算日期配置。
class SproutProfile {
  const SproutProfile({
    this.equippedPot = SproutPot.terracotta,
    this.featuredBadge,
    this.drawPool = SproutDrawPool.all,
    this.showcaseSlots = const [],
    this.ticketBalance = 0,
    this.sinceDay = '',
    this.updatedAt,
  });

  final SproutPot equippedPot;
  final SproutBadgeKind? featuredBadge;
  final SproutDrawPool drawPool;
  final List<SproutShowcaseSlot> showcaseSlots;
  final int ticketBalance;
  final String sinceDay;
  final DateTime? updatedAt;

  SproutProfile copyWith({
    SproutPot? equippedPot,
    SproutBadgeKind? featuredBadge,
    bool clearBadge = false,
    SproutDrawPool? drawPool,
    List<SproutShowcaseSlot>? showcaseSlots,
    int? ticketBalance,
    String? sinceDay,
    DateTime? updatedAt,
  }) {
    return SproutProfile(
      equippedPot: equippedPot ?? this.equippedPot,
      featuredBadge: clearBadge ? null : (featuredBadge ?? this.featuredBadge),
      drawPool: drawPool ?? this.drawPool,
      showcaseSlots: showcaseSlots ?? this.showcaseSlots,
      ticketBalance: ticketBalance ?? this.ticketBalance,
      sinceDay: sinceDay ?? this.sinceDay,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  factory SproutProfile.fromJson(Map<String, dynamic> json) {
    final rawSlots = json['showcase_slots'] as List?;
    final slots = <SproutShowcaseSlot>[
      if (rawSlots != null)
        for (final item in rawSlots)
          if (item is Map<String, dynamic>)
            SproutShowcaseSlot.fromJson(item)
          else if (item is Map)
            SproutShowcaseSlot.fromJson(item.cast<String, dynamic>()),
    ];
    return SproutProfile(
      equippedPot: SproutPot.fromSlug(json['equipped_pot'] as String?),
      featuredBadge: SproutBadgeKind.fromSlug(json['featured_badge'] as String?),
      drawPool: SproutDrawPool.fromSlug(json['draw_pool'] as String?),
      showcaseSlots: List<SproutShowcaseSlot>.unmodifiable(
        slots.where((s) => s.day.isNotEmpty).take(kSproutMaxShowcaseSlots),
      ),
      ticketBalance: math.max(0, _asInt(json['ticket_balance'])),
      sinceDay: '${json['since_day'] ?? ''}'.trim(),
      updatedAt: _parseTime(json['updated_at']),
    );
  }
}

/// 单日抽花记录（每日最多 3 次，slot 为 1..3）。
class SproutDayDraw {
  const SproutDayDraw({
    required this.day,
    this.slot = 1,
    required this.variety,
    this.isPity = false,
    this.drawnAt = '',
  });

  final String day;
  final int slot;
  final SproutVariety variety;
  final bool isPity;
  final String drawnAt;

  double get bonusMultiplier => sproutDrawBonusMultiplier(slot);

  Map<String, dynamic> toJson() => {
        'day': day,
        'slot': slot,
        'variety': variety.slug,
        'is_pity': isPity,
        'drawn_at': drawnAt,
      };

  factory SproutDayDraw.fromJson(Map<String, dynamic> json) {
    final parsedSlot = _asInt(json['slot'], fallback: 1);
    return SproutDayDraw(
      day: '${json['day'] ?? ''}',
      slot: parsedSlot < 1 ? 1 : parsedSlot,
      variety: SproutVariety.fromSlug(json['variety'] as String?) ??
          SproutVariety.sunny,
      isPity: json['is_pity'] == true,
      drawnAt: '${json['drawn_at'] ?? ''}',
    );
  }
}

/// 选出当日主展示抽花标本（最高稀有度优先，同级取最新一抽）。
SproutDayDraw? pickPrimaryDayDraw(List<SproutDayDraw> draws) {
  if (draws.isEmpty) return null;
  var best = draws.first;
  for (var i = 1; i < draws.length; i++) {
    final cur = draws[i];
    final cmp = cur.variety.rarity.index.compareTo(best.variety.rarity.index);
    if (cmp > 0 || (cmp == 0 && cur.slot >= best.slot)) {
      best = cur;
    }
  }
  return best;
}

/// 每日抽花资格（最多 3 抽免费 + 可攒花种券）、当前主题池与 15 抽典藏保底状态。
class SproutLotteryStatus {
  const SproutLotteryStatus({
    this.version = 0,
    this.sinceDay = '',
    this.activePool = SproutDrawPool.all,
    this.pityCount = 0,
    this.pityTarget = kSproutLotteryPityTarget,
    this.remainingToPity = kSproutLotteryPityTarget,
    this.maxDrawsPerDay = kSproutMaxDailyDraws,
    this.drawThresholds = kSproutDrawThresholds,
    this.todayDrawsUnlocked = 0,
    this.todayDrawsUsed = 0,
    this.todayDrawsRemaining = 0,
    this.ticketBalance = 0,
    int? availableDraws,
    this.claimableQuestCount = 0,
    this.nextDrawScore = 150,
    this.todayDraws = const [],
    this.canDrawToday = false,
    this.drawnToday = false,
    this.todayVariety,
    this.todayIsPity = false,
  }) : _availableDraws = availableDraws;

  final int version;
  final String sinceDay;
  final SproutDrawPool activePool;
  final int pityCount;
  final int pityTarget;
  final int remainingToPity;
  final int maxDrawsPerDay;
  final List<int> drawThresholds;
  final int todayDrawsUnlocked;
  final int todayDrawsUsed;
  final int todayDrawsRemaining;
  final int ticketBalance;
  final int? _availableDraws;
  final int claimableQuestCount;
  final int nextDrawScore;
  final List<SproutDayDraw> todayDraws;
  final bool canDrawToday;
  final bool drawnToday;
  final SproutVariety? todayVariety;
  final bool todayIsPity;

  /// 当前总可用抽数（今日剩余免费抽数 + 攒存花种券）。
  int get availableDraws =>
      _availableDraws ?? (math.max(0, todayDrawsRemaining) + math.max(0, ticketBalance));

  double get pityProgress =>
      pityTarget <= 0 ? 0.0 : (pityCount / pityTarget).clamp(0.0, 1.0);

  int get nextDrawSlot => (todayDrawsUsed + 1).clamp(1, maxDrawsPerDay);

  double get nextDrawBonusMultiplier => sproutDrawBonusMultiplier(nextDrawSlot);

  factory SproutLotteryStatus.fromJson(Map<String, dynamic> json) {
    final version = _asInt(json['version']);
    final pityCount = _asInt(json['pity_count']);
    final pityTarget = _asInt(
      json['pity_target'],
      fallback: kSproutLotteryPityTarget,
    );
    final rem = _asInt(
      json['remaining_to_pity'],
      fallback: (pityTarget - pityCount).clamp(1, pityTarget),
    );
    final maxDraws = _asInt(
      json['max_draws_per_day'],
      fallback: kSproutMaxDailyDraws,
    );
    final rawThresholds = json['draw_thresholds'] as List?;
    final thresholds = <int>[
      if (rawThresholds != null)
        for (final item in rawThresholds) _asInt(item),
    ];
    final rawTodayDraws = json['today_draws'] as List?;
    final todayDraws = <SproutDayDraw>[
      if (rawTodayDraws != null)
        for (final item in rawTodayDraws)
          if (item is Map<String, dynamic>)
            SproutDayDraw.fromJson(item)
          else if (item is Map)
            SproutDayDraw.fromJson(item.cast<String, dynamic>()),
    ];
    final drawnToday = json['drawn_today'] == true || todayDraws.isNotEmpty;
    final canDrawToday = json['can_draw_today'] == true;
    final used = _asInt(
      json['today_draws_used'],
      fallback: todayDraws.isNotEmpty ? todayDraws.length : (drawnToday ? 1 : 0),
    );
    final unlocked = _asInt(
      json['today_draws_unlocked'],
      fallback: used + (canDrawToday ? 1 : 0),
    );
    final remaining = _asInt(
      json['today_draws_remaining'],
      fallback: math.max(0, unlocked - used),
    );
    final ticketBalance = math.max(0, _asInt(json['ticket_balance']));
    final availableDraws = json.containsKey('available_draws')
        ? math.max(0, _asInt(json['available_draws']))
        : (math.max(0, remaining) + ticketBalance);
    final claimableQuests = math.max(0, _asInt(json['claimable_quest_count']));
    final nextScore = _asInt(
      json['next_draw_score'],
      fallback: unlocked >= maxDraws ? 0 : sproutThresholdForSlot(unlocked + 1),
    );
    return SproutLotteryStatus(
      version: version,
      sinceDay: '${json['since_day'] ?? ''}'.trim(),
      activePool: SproutDrawPool.fromSlug(json['active_pool'] as String?),
      pityCount: pityCount,
      pityTarget: pityTarget,
      remainingToPity: rem < 1 ? 1 : rem,
      maxDrawsPerDay: maxDraws < 1 ? kSproutMaxDailyDraws : maxDraws,
      drawThresholds:
          thresholds.length == kSproutMaxDailyDraws ? thresholds : kSproutDrawThresholds,
      todayDrawsUnlocked: unlocked,
      todayDrawsUsed: used,
      todayDrawsRemaining: remaining,
      ticketBalance: ticketBalance,
      availableDraws: availableDraws,
      claimableQuestCount: claimableQuests,
      nextDrawScore: nextScore,
      todayDraws: todayDraws,
      canDrawToday: canDrawToday || availableDraws > 0,
      drawnToday: drawnToday,
      todayVariety: SproutVariety.fromSlug(json['today_variety'] as String?) ??
          pickPrimaryDayDraw(todayDraws)?.variety,
      todayIsPity: json['today_is_pity'] == true,
    );
  }
}

/// 轻芽温室每日可领取花种券的任务条目。
class SproutDailyQuest {
  const SproutDailyQuest({
    required this.id,
    required this.titleZh,
    required this.descZh,
    required this.rewardTickets,
    required this.progress,
    required this.target,
    required this.completed,
    required this.claimed,
    this.claimedAt = '',
  });

  final String id;
  final String titleZh;
  final String descZh;
  final int rewardTickets;
  final int progress;
  final int target;
  final bool completed;
  final bool claimed;
  final String claimedAt;

  bool get canClaim => completed && !claimed;

  double get ratio => target <= 0
      ? (completed ? 1.0 : 0.0)
      : (progress / target).clamp(0.0, 1.0);

  SproutDailyQuest copyWith({
    int? progress,
    bool? completed,
    bool? claimed,
    String? claimedAt,
  }) {
    return SproutDailyQuest(
      id: id,
      titleZh: titleZh,
      descZh: descZh,
      rewardTickets: rewardTickets,
      progress: progress ?? this.progress,
      target: target,
      completed: completed ?? this.completed,
      claimed: claimed ?? this.claimed,
      claimedAt: claimedAt ?? this.claimedAt,
    );
  }

  factory SproutDailyQuest.fromJson(Map<String, dynamic> json) {
    return SproutDailyQuest(
      id: '${json['id'] ?? ''}'.trim(),
      titleZh: '${json['title_zh'] ?? ''}'.trim(),
      descZh: '${json['desc_zh'] ?? ''}'.trim(),
      rewardTickets: math.max(1, _asInt(json['reward_tickets'], fallback: 1)),
      progress: math.max(0, _asInt(json['progress'])),
      target: math.max(1, _asInt(json['target'], fallback: 1)),
      completed: json['completed'] == true,
      claimed: json['claimed'] == true,
      claimedAt: '${json['claimed_at'] ?? ''}'.trim(),
    );
  }
}

/// 领取每日任务花种券后的响应结构。
class SproutClaimQuestResult {
  const SproutClaimQuestResult({
    required this.questId,
    required this.rewardTickets,
    required this.ticketBalance,
    required this.garden,
  });

  final String questId;
  final int rewardTickets;
  final int ticketBalance;
  final SproutGardenSnapshot garden;

  factory SproutClaimQuestResult.fromJson(Map<String, dynamic> json) {
    final garden = SproutGardenSnapshot.fromJson(
      (json['garden'] as Map<String, dynamic>?) ?? const {},
    );
    return SproutClaimQuestResult(
      questId: '${json['quest_id'] ?? ''}'.trim(),
      rewardTickets: math.max(0, _asInt(json['reward_tickets'])),
      ticketBalance: math.max(
        0,
        _asInt(json['ticket_balance'], fallback: garden.lottery.ticketBalance),
      ),
      garden: garden,
    );
  }
}

/// 单抽或五连抽中的单株花卉揭晓项。
class SproutDrawItem {
  const SproutDrawItem({
    required this.day,
    this.drawSlot = 1,
    this.bonusMultiplier = 1.0,
    required this.variety,
    required this.isNewVariety,
    required this.isPity,
  });

  final String day;
  final int drawSlot;
  final double bonusMultiplier;
  final SproutVariety variety;
  final bool isNewVariety;
  final bool isPity;

  factory SproutDrawItem.fromJson(Map<String, dynamic> json) {
    final slot = _asInt(json['draw_slot'], fallback: 1);
    final mult = _asDouble(json['bonus_multiplier']) ??
        sproutDrawBonusMultiplier(slot);
    return SproutDrawItem(
      day: '${json['day'] ?? ''}',
      drawSlot: slot < 1 ? 1 : slot,
      bonusMultiplier: mult <= 0 ? 1.0 : mult,
      variety: SproutVariety.fromSlug(json['variety'] as String?) ??
          SproutVariety.sunny,
      isNewVariety: json['is_new_variety'] == true,
      isPity: json['is_pity'] == true,
    );
  }
}

/// 单次或五连抽取花朵的揭晓结果。
class SproutDrawResult {
  const SproutDrawResult({
    required this.day,
    this.count = 1,
    this.drawSlot = 1,
    this.bonusMultiplier = 1.0,
    this.drawsUsedToday = 1,
    this.drawsUnlockedToday = 1,
    this.maxDrawsPerDay = kSproutMaxDailyDraws,
    this.ticketBalance = 0,
    required this.variety,
    required this.isNewVariety,
    required this.isPity,
    required this.pityCount,
    required this.pityTarget,
    this.draws = const [],
    required this.garden,
  });

  final String day;
  final int count;
  final int drawSlot;
  final double bonusMultiplier;
  final int drawsUsedToday;
  final int drawsUnlockedToday;
  final int maxDrawsPerDay;
  final int ticketBalance;
  final SproutVariety variety;
  final bool isNewVariety;
  final bool isPity;
  final int pityCount;
  final int pityTarget;
  final List<SproutDrawItem> draws;
  final SproutGardenSnapshot garden;

  int get drawsRemainingToday =>
      math.max(0, drawsUnlockedToday - drawsUsedToday);

  int get availableDrawsAfter => garden.lottery.availableDraws;

  /// 统一返回本次抽到的全部株数（单抽为 1 条，五连抽为 5 条）。
  List<SproutDrawItem> get effectiveDraws => draws.isNotEmpty
      ? draws
      : [
          SproutDrawItem(
            day: day,
            drawSlot: drawSlot,
            bonusMultiplier: bonusMultiplier,
            variety: variety,
            isNewVariety: isNewVariety,
            isPity: isPity,
          ),
        ];

  bool get isMultiDraw => effectiveDraws.length > 1;

  factory SproutDrawResult.fromJson(Map<String, dynamic> json) {
    final garden = SproutGardenSnapshot.fromJson(
      (json['garden'] as Map<String, dynamic>?) ?? const {},
    );
    final slot = _asInt(
      json['draw_slot'],
      fallback: garden.lottery.todayDrawsUsed > 0
          ? garden.lottery.todayDrawsUsed
          : 1,
    );
    final mult = _asDouble(json['bonus_multiplier']) ??
        sproutDrawBonusMultiplier(slot);
    final rawDraws = json['draws'] as List?;
    final parsedDraws = <SproutDrawItem>[
      if (rawDraws != null)
        for (final item in rawDraws)
          if (item is Map<String, dynamic>)
            SproutDrawItem.fromJson(item)
          else if (item is Map)
            SproutDrawItem.fromJson(item.cast<String, dynamic>()),
    ];
    final count = _asInt(
      json['count'],
      fallback: parsedDraws.isNotEmpty ? parsedDraws.length : 1,
    );
    return SproutDrawResult(
      day: '${json['day'] ?? ''}',
      count: count < 1 ? 1 : count,
      drawSlot: slot < 1 ? 1 : slot,
      bonusMultiplier: mult <= 0 ? 1.0 : mult,
      drawsUsedToday: _asInt(
        json['draws_used_today'],
        fallback: garden.lottery.todayDrawsUsed,
      ),
      drawsUnlockedToday: _asInt(
        json['draws_unlocked_today'],
        fallback: garden.lottery.todayDrawsUnlocked,
      ),
      maxDrawsPerDay: _asInt(
        json['max_draws_per_day'],
        fallback: garden.lottery.maxDrawsPerDay,
      ),
      ticketBalance: math.max(
        0,
        _asInt(json['ticket_balance'], fallback: garden.lottery.ticketBalance),
      ),
      variety: SproutVariety.fromSlug(json['variety'] as String?) ??
          (parsedDraws.isNotEmpty ? parsedDraws.last.variety : SproutVariety.sunny),
      isNewVariety: json['is_new_variety'] == true,
      isPity: json['is_pity'] == true,
      pityCount: _asInt(json['pity_count']),
      pityTarget: _asInt(
        json['pity_target'],
        fallback: kSproutLotteryPityTarget,
      ),
      draws: List<SproutDrawItem>.unmodifiable(parsedDraws),
      garden: garden,
    );
  }
}

/// 今日某项特征或目标达成进度。
class SproutTraitProgress {
  const SproutTraitProgress({
    required this.variety,
    required this.labelZh,
    required this.currentText,
    required this.ratio,
    this.qualified = false,
  });

  final SproutVariety variety;
  final String labelZh;
  final String currentText;
  final double ratio;
  final bool qualified;

  factory SproutTraitProgress.fromJson(Map<String, dynamic> json) {
    final v =
        SproutVariety.fromSlug(json['variety'] as String?) ?? SproutVariety.sunny;
    final rawLabel = '${json['label_zh'] ?? ''}'.trim();
    return SproutTraitProgress(
      variety: v,
      labelZh: rawLabel.isNotEmpty ? rawLabel : v.labelZh,
      currentText: '${json['current_text'] ?? ''}',
      ratio: (_asDouble(json['ratio']) ?? 0.0).clamp(0.0, 1.0),
      qualified: json['qualified'] == true,
    );
  }
}

/// 今日抽花与保底提示信息。
class SproutTodayForecast {
  const SproutTodayForecast({
    this.candidateVariety,
    this.qualifyingVarieties = const [],
    this.hintZh = '',
    this.traits = const [],
  });

  final SproutVariety? candidateVariety;
  final List<SproutVariety> qualifyingVarieties;
  final String hintZh;
  final List<SproutTraitProgress> traits;

  factory SproutTodayForecast.fromJson(Map<String, dynamic> json) {
    final rawList = (json['qualifying_varieties'] as List? ?? const []);
    final list = <SproutVariety>[];
    for (final item in rawList) {
      final v = SproutVariety.fromSlug('$item');
      if (v != null) list.add(v);
    }
    final rawTraits = (json['traits'] as List? ?? const []);
    final traitList = <SproutTraitProgress>[];
    for (final item in rawTraits) {
      if (item is Map<String, dynamic>) {
        traitList.add(SproutTraitProgress.fromJson(item));
      }
    }
    return SproutTodayForecast(
      candidateVariety:
          SproutVariety.fromSlug(json['candidate_variety'] as String?),
      qualifyingVarieties: list,
      hintZh: '${json['hint_zh'] ?? ''}',
      traits: traitList,
    );
  }
}

/// 单日轻芽温室标本记录。
class SproutDaySpecimen {
  const SproutDaySpecimen({
    required this.day,
    required this.score,
    required this.stage,
    this.variety,
    this.draws = const [],
    this.drawCount = 0,
    this.drawsUnlocked = 0,
    this.drawsRemaining = 0,
    this.traits = const [],
    this.drawPending = false,
    this.isPity = false,
    this.realUsage = 0,
    this.eventCount = 0,
    this.sessionCount = 0,
    this.cacheHitRate,
    this.reasoningTokens = 0,
    this.machineCount = 0,
    this.agentCount = 0,
    this.topAgent = '',
    this.topProject = '',
    this.isRecord = false,
    this.note = '',
    this.harvestedAt = '',
    this.pinned = false,
  });

  final String day;
  final int score;
  final SproutStage stage;
  final SproutVariety? variety;
  final List<SproutDayDraw> draws;
  final int drawCount;
  final int drawsUnlocked;
  final int drawsRemaining;
  final List<SproutVariety> traits;
  final bool drawPending;
  final bool isPity;
  final int realUsage;
  final int eventCount;
  final int sessionCount;
  final double? cacheHitRate;
  final int reasoningTokens;
  final int machineCount;
  final int agentCount;
  final String topAgent;
  final String topProject;
  final bool isRecord;
  final String note;
  final String harvestedAt;
  final bool pinned;

  bool get isBloom => stage == SproutStage.bloom && variety != null;
  bool get isHarvested => harvestedAt.isNotEmpty;
  bool get isPinned => pinned;
  int get effectiveDrawCount =>
      draws.isNotEmpty ? draws.length : (drawCount > 0 ? drawCount : (variety != null ? 1 : 0));

  String get displayName {
    if (variety != null) return variety!.labelZh;
    if (drawPending) return '今日花朵待抽取';
    return stage.labelZh;
  }

  SproutDaySpecimen copyWith({
    SproutStage? stage,
    SproutVariety? variety,
    bool clearVariety = false,
    List<SproutDayDraw>? draws,
    int? drawCount,
    int? drawsUnlocked,
    int? drawsRemaining,
    bool? drawPending,
    bool? isPity,
    bool? isRecord,
    String? note,
    String? harvestedAt,
    bool? pinned,
  }) {
    return SproutDaySpecimen(
      day: day,
      score: score,
      stage: stage ?? this.stage,
      variety: clearVariety ? null : (variety ?? this.variety),
      draws: draws ?? this.draws,
      drawCount: drawCount ?? this.drawCount,
      drawsUnlocked: drawsUnlocked ?? this.drawsUnlocked,
      drawsRemaining: drawsRemaining ?? this.drawsRemaining,
      traits: traits,
      drawPending: drawPending ?? this.drawPending,
      isPity: isPity ?? this.isPity,
      realUsage: realUsage,
      eventCount: eventCount,
      sessionCount: sessionCount,
      cacheHitRate: cacheHitRate,
      reasoningTokens: reasoningTokens,
      machineCount: machineCount,
      agentCount: agentCount,
      topAgent: topAgent,
      topProject: topProject,
      isRecord: isRecord ?? this.isRecord,
      note: note ?? this.note,
      harvestedAt: harvestedAt ?? this.harvestedAt,
      pinned: pinned ?? this.pinned,
    );
  }

  factory SproutDaySpecimen.fromJson(Map<String, dynamic> json) {
    final day = '${json['day'] ?? ''}';
    final score = _asInt(json['score']);
    final rawTraits = (json['traits'] as List? ?? const []);
    final traits = <SproutVariety>[];
    for (final item in rawTraits) {
      final v = SproutVariety.fromSlug('$item');
      if (v != null) traits.add(v);
    }
    final rawDraws = (json['draws'] as List? ?? const []);
    final parsedDraws = <SproutDayDraw>[];
    for (final item in rawDraws) {
      if (item is Map<String, dynamic>) {
        parsedDraws.add(SproutDayDraw.fromJson(item));
      } else if (item is Map) {
        parsedDraws.add(SproutDayDraw.fromJson(item.cast<String, dynamic>()));
      }
    }
    final parsedVariety = SproutVariety.fromSlug(json['variety'] as String?) ??
        pickPrimaryDayDraw(parsedDraws)?.variety;
    final harvestedAt = '${json['harvested_at'] ?? ''}';
    final isPity = json['is_pity'] == true;
    final draws = parsedDraws.isNotEmpty
        ? parsedDraws
        : (parsedVariety != null
            ? [
                SproutDayDraw(
                  day: day,
                  slot: 1,
                  variety: parsedVariety,
                  isPity: isPity,
                  drawnAt: harvestedAt,
                ),
              ]
            : const <SproutDayDraw>[]);
    final drawCount = _asInt(json['draw_count'], fallback: draws.length);
    final drawsUnlocked = _asInt(
      json['draws_unlocked'],
      fallback: math.max(drawCount, sproutUnlockedDrawsFromScore(score)),
    );
    final drawPending = json['draw_pending'] == true;
    final drawsRemaining = _asInt(
      json['draws_remaining'],
      fallback: drawPending ? math.max(1, drawsUnlocked - drawCount) : 0,
    );
    return SproutDaySpecimen(
      day: day,
      score: score,
      stage: SproutStage.fromSlug('${json['stage'] ?? 'seed'}'),
      variety: parsedVariety,
      draws: draws,
      drawCount: drawCount,
      drawsUnlocked: drawsUnlocked,
      drawsRemaining: drawsRemaining,
      traits: traits,
      drawPending: drawPending || drawsRemaining > 0,
      isPity: isPity,
      realUsage: _asInt(json['real_usage']),
      eventCount: _asInt(json['event_count']),
      sessionCount: _asInt(json['session_count']),
      cacheHitRate: _asDouble(json['cache_hit_rate']),
      reasoningTokens: _asInt(json['reasoning_tokens']),
      machineCount: _asInt(json['machine_count']),
      agentCount: _asInt(json['agent_count']),
      topAgent: '${json['top_agent'] ?? ''}',
      topProject: '${json['top_project'] ?? ''}',
      isRecord: json['is_record'] == true,
      note: '${json['note'] ?? ''}',
      harvestedAt: harvestedAt,
      pinned: json['pinned'] == true,
    );
  }
}

/// 品种图鉴条目状态。
class SproutVarietyProgress {
  const SproutVarietyProgress({
    required this.variety,
    required this.unlocked,
    required this.count,
    this.firstDay = '',
    this.lastDay = '',
  });

  final SproutVariety variety;
  final bool unlocked;
  final int count;
  final String firstDay;
  final String lastDay;

  factory SproutVarietyProgress.fromJson(Map<String, dynamic> json) {
    return SproutVarietyProgress(
      variety: SproutVariety.fromSlug(json['id'] as String?) ??
          SproutVariety.sunny,
      unlocked: json['unlocked'] == true,
      count: _asInt(json['count']),
      firstDay: '${json['first_day'] ?? ''}',
      lastDay: '${json['last_day'] ?? ''}',
    );
  }
}

/// 花盆解锁与装备状态（支持按累计开花数或本主题图鉴收录种数解锁）。
class SproutPotStatus {
  const SproutPotStatus({
    required this.pot,
    required this.requiredBlooms,
    this.unlockKind = 'blooms',
    this.progress = 0,
    this.target = 0,
    required this.unlocked,
    required this.equipped,
  });

  final SproutPot pot;
  final int requiredBlooms;
  final String unlockKind;
  final int progress;
  final int target;
  final bool unlocked;
  final bool equipped;

  bool get isThemeVarietyUnlock =>
      unlockKind == 'theme_varieties' || pot.isThemeVarietyUnlock;

  int get effectiveTarget => target > 0 ? target : requiredBlooms;

  SproutPotStatus copyWith({bool? equipped}) {
    return SproutPotStatus(
      pot: pot,
      requiredBlooms: requiredBlooms,
      unlockKind: unlockKind,
      progress: progress,
      target: target,
      unlocked: unlocked,
      equipped: equipped ?? this.equipped,
    );
  }

  factory SproutPotStatus.fromJson(Map<String, dynamic> json) {
    final pot = SproutPot.fromSlug(json['id'] as String?);
    final req = _asInt(
      json['required_blooms'],
      fallback: pot.requiredBlooms,
    );
    final rawKind = '${json['unlock_kind'] ?? ''}'.trim();
    final kind = rawKind.isNotEmpty
        ? rawKind
        : (pot.isThemeVarietyUnlock ? 'theme_varieties' : 'blooms');
    final target = _asInt(json['target'], fallback: req);
    return SproutPotStatus(
      pot: pot,
      requiredBlooms: req,
      unlockKind: kind,
      progress: _asInt(json['progress']),
      target: target,
      unlocked: json['unlocked'] == true,
      equipped: json['equipped'] == true,
    );
  }
}

/// 里程碑徽章状态。
class SproutBadgeStatus {
  const SproutBadgeStatus({
    required this.badge,
    required this.unlocked,
    required this.progress,
    required this.target,
    this.unlockedDay = '',
    this.featured = false,
  });

  final SproutBadgeKind badge;
  final bool unlocked;
  final int progress;
  final int target;
  final String unlockedDay;
  final bool featured;

  double get ratio => target <= 0 ? 1.0 : (progress / target).clamp(0.0, 1.0);

  SproutBadgeStatus copyWith({bool? featured}) {
    return SproutBadgeStatus(
      badge: badge,
      unlocked: unlocked,
      progress: progress,
      target: target,
      unlockedDay: unlockedDay,
      featured: featured ?? this.featured,
    );
  }

  factory SproutBadgeStatus.fromJson(Map<String, dynamic> json) {
    return SproutBadgeStatus(
      badge: SproutBadgeKind.fromSlug(json['id'] as String?) ??
          SproutBadgeKind.firstBloom,
      unlocked: json['unlocked'] == true,
      progress: _asInt(json['progress']),
      target: _asInt(json['target'], fallback: 1),
      unlockedDay: '${json['unlocked_day'] ?? ''}',
      featured: json['featured'] == true,
    );
  }
}

/// 轻芽温室完整快照。
class SproutGardenSnapshot {
  const SproutGardenSnapshot({
    required this.today,
    required this.windowDays,
    required this.summary,
    required this.profile,
    this.lottery = const SproutLotteryStatus(),
    this.dailyQuests = const [],
    required this.todayForecast,
    required this.days,
    required this.almanac,
    required this.pots,
    required this.badges,
  });

  final String today;
  final int windowDays;
  final SproutGardenSummary summary;
  final SproutProfile profile;
  final SproutLotteryStatus lottery;
  final List<SproutDailyQuest> dailyQuests;
  final SproutTodayForecast todayForecast;
  final List<SproutDaySpecimen> days;
  final List<SproutVarietyProgress> almanac;
  final List<SproutPotStatus> pots;
  final List<SproutBadgeStatus> badges;

  int get claimableQuestCount {
    final fromList = dailyQuests.where((q) => q.canClaim).length;
    return dailyQuests.isNotEmpty ? fromList : lottery.claimableQuestCount;
  }

  SproutDaySpecimen? get todaySpecimen {
    for (var i = days.length - 1; i >= 0; i--) {
      if (days[i].day == today) return days[i];
    }
    return days.isNotEmpty ? days.last : null;
  }

  int get unlockedVarietyCount => almanac.where((e) => e.unlocked).length;
  int get unlockedBadgeCount => badges.where((e) => e.unlocked).length;

  /// 温室精选花架展示标本（最多 5 盆：置顶优先 → 已收录优先 → 稀有/最新补位）。
  List<SproutDaySpecimen> get showcaseSpecimens {
    final blooms = days.where((d) => d.isBloom && d.variety != null).toList();
    if (blooms.isEmpty) return const [];
    blooms.sort((a, b) {
      if (a.isPinned != b.isPinned) return a.isPinned ? -1 : 1;
      if (a.isHarvested != b.isHarvested) return a.isHarvested ? -1 : 1;
      if (a.isRecord != b.isRecord) return a.isRecord ? -1 : 1;
      if (!a.isPinned && !a.isHarvested) {
        final ra = a.variety?.rarity.index ?? 0;
        final rb = b.variety?.rarity.index ?? 0;
        if (ra != rb) return rb.compareTo(ra);
      }
      return b.day.compareTo(a.day);
    });
    return blooms.take(kSproutMaxShowcaseSlots).toList();
  }

  /// 解析精选展示架当前生效的 0..5 个陈列位（优先使用用户自由排序与独立花器配置，未配置时回退自动精选）。
  List<SproutShowcaseEntry> get resolvedShowcaseEntries {
    final unlockedPots = {
      for (final p in pots)
        if (p.unlocked) p.pot,
    };
    final byDay = {for (final d in days) d.day: d};
    if (profile.showcaseSlots.isNotEmpty) {
      final out = <SproutShowcaseEntry>[];
      final seen = <String>{};
      for (final slot in profile.showcaseSlots) {
        if (out.length >= kSproutMaxShowcaseSlots) break;
        final spec = byDay[slot.day];
        if (spec == null || !spec.isBloom || spec.variety == null) continue;
        SproutVariety? pickedVariety;
        var resolvedDrawSlot = slot.drawSlot;
        if (slot.drawSlot > 0 && spec.draws.isNotEmpty) {
          for (final d in spec.draws) {
            if (d.slot == slot.drawSlot) {
              pickedVariety = d.variety;
              break;
            }
          }
        }
        if (pickedVariety == null) {
          pickedVariety = spec.variety!;
          resolvedDrawSlot = 0;
        }
        final key = '${spec.day}#$resolvedDrawSlot';
        if (!seen.add(key)) continue;
        final customPot = (slot.pot != null &&
                (unlockedPots.isEmpty || unlockedPots.contains(slot.pot)))
            ? slot.pot
            : null;
        out.add(
          SproutShowcaseEntry(
            specimen: spec,
            variety: pickedVariety,
            drawSlot: resolvedDrawSlot,
            pot: customPot ?? profile.equippedPot,
            customPot: customPot,
            isCustomSlot: true,
          ),
        );
      }
      if (out.isNotEmpty) return out;
    }

    return [
      for (final spec in showcaseSpecimens)
        SproutShowcaseEntry(
          specimen: spec,
          variety: spec.variety!,
          drawSlot: 0,
          pot: profile.equippedPot,
        ),
    ];
  }

  /// 列出所有可挑选上展示架的历史开花条目（同一天多抽支持逐株挑选）。
  List<SproutShowcaseEntry> get allBloomCandidates {
    final out = <SproutShowcaseEntry>[];
    for (var i = days.length - 1; i >= 0; i--) {
      final spec = days[i];
      if (!spec.isBloom || spec.variety == null) continue;
      if (spec.draws.length > 1) {
        for (final draw in spec.draws.reversed) {
          out.add(
            SproutShowcaseEntry(
              specimen: spec,
              variety: draw.variety,
              drawSlot: draw.slot,
              pot: profile.equippedPot,
            ),
          );
        }
      } else {
        out.add(
          SproutShowcaseEntry(
            specimen: spec,
            variety: spec.variety!,
            drawSlot: 0,
            pot: profile.equippedPot,
          ),
        );
      }
    }
    return out;
  }

  SproutGardenSnapshot withProfile(SproutProfile next) {
    final nextLottery = SproutLotteryStatus(
      version: lottery.version,
      sinceDay: lottery.sinceDay,
      activePool: next.drawPool,
      pityCount: lottery.pityCount,
      pityTarget: lottery.pityTarget,
      remainingToPity: lottery.remainingToPity,
      maxDrawsPerDay: lottery.maxDrawsPerDay,
      drawThresholds: lottery.drawThresholds,
      todayDrawsUnlocked: lottery.todayDrawsUnlocked,
      todayDrawsUsed: lottery.todayDrawsUsed,
      todayDrawsRemaining: lottery.todayDrawsRemaining,
      ticketBalance: next.ticketBalance > 0 ? next.ticketBalance : lottery.ticketBalance,
      availableDraws: math.max(0, lottery.todayDrawsRemaining) +
          (next.ticketBalance > 0 ? next.ticketBalance : lottery.ticketBalance),
      claimableQuestCount: claimableQuestCount,
      nextDrawScore: lottery.nextDrawScore,
      todayDraws: lottery.todayDraws,
      canDrawToday: lottery.canDrawToday ||
          (next.ticketBalance > 0 ? next.ticketBalance : lottery.ticketBalance) > 0,
      drawnToday: lottery.drawnToday,
      todayVariety: lottery.todayVariety,
      todayIsPity: lottery.todayIsPity,
    );
    return SproutGardenSnapshot(
      today: today,
      windowDays: windowDays,
      summary: summary,
      profile: next,
      lottery: nextLottery,
      dailyQuests: dailyQuests,
      todayForecast: todayForecast,
      days: days,
      almanac: almanac,
      pots: [
        for (final p in pots) p.copyWith(equipped: p.pot == next.equippedPot),
      ],
      badges: [
        for (final b in badges)
          b.copyWith(featured: next.featuredBadge == b.badge && b.unlocked),
      ],
    );
  }

  SproutGardenSnapshot withDayUpdated(
    String day, {
    String? note,
    String? harvestedAt,
    bool? pinned,
  }) {
    final updatedQuests = [
      for (final q in dailyQuests)
        if (day == today && q.id == 'daily_care_note' && note != null && note.trim().isNotEmpty)
          q.copyWith(progress: 1, completed: true)
        else
          q,
    ];
    final nextClaimable = updatedQuests.where((q) => q.canClaim).length;
    final nextLottery = nextClaimable == lottery.claimableQuestCount
        ? lottery
        : SproutLotteryStatus(
            version: lottery.version,
            sinceDay: lottery.sinceDay,
            activePool: lottery.activePool,
            pityCount: lottery.pityCount,
            pityTarget: lottery.pityTarget,
            remainingToPity: lottery.remainingToPity,
            maxDrawsPerDay: lottery.maxDrawsPerDay,
            drawThresholds: lottery.drawThresholds,
            todayDrawsUnlocked: lottery.todayDrawsUnlocked,
            todayDrawsUsed: lottery.todayDrawsUsed,
            todayDrawsRemaining: lottery.todayDrawsRemaining,
            ticketBalance: lottery.ticketBalance,
            availableDraws: lottery.availableDraws,
            claimableQuestCount: nextClaimable,
            nextDrawScore: lottery.nextDrawScore,
            todayDraws: lottery.todayDraws,
            canDrawToday: lottery.canDrawToday,
            drawnToday: lottery.drawnToday,
            todayVariety: lottery.todayVariety,
            todayIsPity: lottery.todayIsPity,
          );
    return SproutGardenSnapshot(
      today: today,
      windowDays: windowDays,
      summary: summary,
      profile: profile,
      lottery: nextLottery,
      dailyQuests: updatedQuests,
      todayForecast: todayForecast,
      days: [
        for (final d in days)
          d.day == day
              ? d.copyWith(
                  note: note,
                  harvestedAt: harvestedAt,
                  pinned: pinned,
                )
              : d,
      ],
      almanac: almanac,
      pots: pots,
      badges: badges,
    );
  }

  factory SproutGardenSnapshot.fromJson(Map<String, dynamic> json) {
    final today = '${json['today'] ?? ''}';
    final summary = SproutGardenSummary.fromJson(
      (json['summary'] as Map<String, dynamic>?) ?? const {},
    );
    final lottery = SproutLotteryStatus.fromJson(
      (json['lottery'] as Map<String, dynamic>?) ?? const {},
    );
    final days = [
      for (final e in (json['days'] as List? ?? const []))
        if (e is Map<String, dynamic>) SproutDaySpecimen.fromJson(e),
    ];
    final dailyQuests = [
      for (final e in (json['daily_quests'] as List? ?? const []))
        if (e is Map<String, dynamic>)
          SproutDailyQuest.fromJson(e)
        else if (e is Map)
          SproutDailyQuest.fromJson(e.cast<String, dynamic>()),
    ];
    final forecast = SproutTodayForecast.fromJson(
      (json['today_forecast'] as Map<String, dynamic>?) ?? const {},
    );
    return SproutGardenSnapshot(
      today: today,
      windowDays: _asInt(json['window_days'], fallback: 90),
      summary: summary,
      profile: SproutProfile.fromJson(
        (json['profile'] as Map<String, dynamic>?) ?? const {},
      ),
      lottery: lottery,
      dailyQuests: List<SproutDailyQuest>.unmodifiable(dailyQuests),
      todayForecast: forecast,
      days: days,
      almanac: [
        for (final e in (json['almanac'] as List? ?? const []))
          if (e is Map<String, dynamic>) SproutVarietyProgress.fromJson(e),
      ],
      pots: [
        for (final e in (json['pots'] as List? ?? const []))
          if (e is Map<String, dynamic>) SproutPotStatus.fromJson(e),
      ],
      badges: [
        for (final e in (json['badges'] as List? ?? const []))
          if (e is Map<String, dynamic>) SproutBadgeStatus.fromJson(e),
      ],
    );
  }
}

/// 本地抽花与起算日重算结果（供演示模式及未升级服务端无缝切换使用）。
class LocalLotteryEvaluation {
  const LocalLotteryEvaluation({
    required this.garden,
    required this.autoSettled,
    required this.pityBeforeNext,
    required this.unlockedBeforeNext,
    required this.recentBeforeNext,
    required this.sameDayBeforeNext,
  });

  final SproutGardenSnapshot garden;
  final List<SproutDayDraw> autoSettled;
  final int pityBeforeNext;
  final Set<SproutVariety> unlockedBeforeNext;
  final List<SproutVariety> recentBeforeNext;
  final List<SproutVariety> sameDayBeforeNext;
}

/// 按所选主题池执行抽花权重 + 15 抽传说硬保底 + 档位稀有加成（1.0x/1.2x/1.5x）+ 新品种加成 + 防连重与同日防重抽取一株花朵。
({SproutVariety variety, bool isPity}) drawLotteryVariety({
  required int pityCount,
  required Set<SproutVariety> unlocked,
  required List<SproutVariety> recentVarieties,
  List<SproutVariety> sameDayUsed = const [],
  required List<SproutVariety> affinityTraits,
  int drawSlot = 1,
  SproutDrawPool pool = SproutDrawPool.all,
  required double Function() nextUnitRandom,
}) {
  final poolLegendaries = sproutLegendariesForPool(pool);
  if (pityCount + 1 >= kSproutLotteryPityTarget) {
    final candidates =
        poolLegendaries.isNotEmpty ? poolLegendaries : kSproutLegendaryPool;
    final missing = [
      for (final leg in candidates)
        if (!unlocked.contains(leg)) leg,
    ];
    if (missing.isNotEmpty) {
      return (variety: missing.first, isPity: true);
    }
    final pickIdx = (nextUnitRandom().clamp(0.0, 0.9999999) * candidates.length)
        .floor()
        .clamp(0, candidates.length - 1);
    return (variety: candidates[pickIdx], isPity: true);
  }

  const baseWeights = <SproutVariety, double>{
    SproutVariety.sunny: 220,
    SproutVariety.dew: 115,
    SproutVariety.moonlight: 115,
    SproutVariety.sakura: 115,
    SproutVariety.twin: 70,
    SproutVariety.cloud: 70,
    SproutVariety.frost: 70,
    SproutVariety.amber: 70,
    SproutVariety.lotus: 70,
    SproutVariety.wisteria: 70,
    SproutVariety.golden: 28,
    SproutVariety.aurora: 28,
    SproutVariety.cnYingchun: 55,
    SproutVariety.cnPeach: 55,
    SproutVariety.cnGardenia: 55,
    SproutVariety.cnChinarose: 55,
    SproutVariety.cnApricot: 58,
    SproutVariety.cnBegonia: 58,
    SproutVariety.cnAzalea: 58,
    SproutVariety.cnPomegranate: 58,
    SproutVariety.cnOsmanthus: 58,
    SproutVariety.cnNarcissus: 58,
    SproutVariety.cnOrchid: 60,
    SproutVariety.cnChrysanthemum: 60,
    SproutVariety.cnRedLotus: 60,
    SproutVariety.cnCamellia: 60,
    SproutVariety.cnMagnolia: 60,
    SproutVariety.cnHibiscus: 60,
    SproutVariety.cnWintersweet: 60,
    SproutVariety.cnPlum: 19,
    SproutVariety.cnPeony: 19,
    SproutVariety.cnQionghua: 19,
  };

  final blocked = <SproutVariety>{};
  for (var i = recentVarieties.length - 1;
      i >= 0 && blocked.length < 2;
      i--) {
    final v = recentVarieties[i];
    if (!v.isLegendary) {
      blocked.add(v);
    }
  }
  for (final v in sameDayUsed) {
    if (!v.isLegendary) {
      blocked.add(v);
    }
  }
  final affinityTraitKeys = <String>{
    for (final v in affinityTraits) v.slug,
    for (final v in affinityTraits)
      if (v.affinityTraitKey != null) v.affinityTraitKey!,
  };
  final bonusMult = sproutDrawBonusMultiplier(drawSlot);
  final poolVarieties = [
    for (final v in SproutVariety.values)
      if (pool.containsVariety(v)) v,
  ];
  final legCount = math.max(1, poolLegendaries.length);
  final poolScale = pool == SproutDrawPool.all ? 2 : 1;
  final softPityW = pityCount == kSproutLotteryPityTarget - 3
      ? math.max(20.0, (130.0 * poolScale) / legCount)
      : (pityCount >= kSproutLotteryPityTarget - 2
          ? math.max(40.0, (250.0 * poolScale) / legCount)
          : 0.0);

  List<({SproutVariety v, double w})> buildPool({required bool ignoreBlock}) {
    final list = <({SproutVariety v, double w})>[];
    for (final v in poolVarieties) {
      if (!ignoreBlock && !v.isLegendary && blocked.contains(v)) {
        continue;
      }
      var w = baseWeights[v] ?? 60.0;
      if (v.isLegendary) {
        if (softPityW > w) {
          w = softPityW;
        }
        if (bonusMult > 1.0) {
          w *= bonusMult;
        }
        if (!unlocked.contains(v)) {
          w *= 1.65;
        }
      } else {
        if (v.rarity == SproutRarity.rare && bonusMult > 1.0) {
          w *= bonusMult;
        }
        if (!unlocked.contains(v)) {
          w *= 1.85;
        }
        final tk = v.affinityTraitKey;
        if (affinityTraitKeys.contains(v.slug) ||
            (tk != null && affinityTraitKeys.contains(tk))) {
          w *= 1.25;
        }
      }
      list.add((v: v, w: w));
    }
    return list;
  }

  var weightedPool = buildPool(ignoreBlock: false);
  if (weightedPool.isEmpty) {
    weightedPool = buildPool(ignoreBlock: true);
  }
  final totalW = weightedPool.fold<double>(0, (s, e) => s + e.w);
  final roll = nextUnitRandom().clamp(0.0, 0.9999999) * totalW;
  var acc = 0.0;
  for (final item in weightedPool) {
    acc += item.w;
    if (roll < acc) {
      return (variety: item.v, isPity: false);
    }
  }
  return (variety: weightedPool.last.v, isPity: false);
}

/// 五连抽若全部为常规品种，则将最后一株升格为当前池内的进阶或稀有品种（与服务端一致）。
SproutVariety upgradeGuaranteedUncommonOrRare({
  required SproutDrawPool pool,
  required Set<SproutVariety> unlocked,
  required double Function() nextUnitRandom,
}) {
  final candidates = [
    for (final v in SproutVariety.values)
      if (pool.containsVariety(v) &&
          (v.rarity == SproutRarity.uncommon || v.rarity == SproutRarity.rare))
        v,
  ];
  if (candidates.isEmpty) return SproutVariety.sakura;
  final missing = [
    for (final v in candidates)
      if (!unlocked.contains(v)) v,
  ];
  final source = missing.isNotEmpty ? missing : candidates;
  final idx = (nextUnitRandom().clamp(0.0, 0.9999999) * source.length)
      .floor()
      .clamp(0, source.length - 1);
  return source[idx];
}

/// 生成每日可领取花种券的 5 项温室任务（与服务端定义完全一致）。
List<SproutDailyQuest> buildDailySproutQuests({
  required SproutDaySpecimen? todaySpec,
  Map<String, String> claimedQuests = const {},
}) {
  final score = todaySpec?.score ?? 0;
  final hasNote = (todaySpec?.note.trim().isNotEmpty ?? false);

  SproutDailyQuest make({
    required String id,
    required String title,
    required String desc,
    required int reward,
    required int progress,
    required int target,
    required bool completed,
  }) {
    final claimedAt = claimedQuests[id] ?? '';
    return SproutDailyQuest(
      id: id,
      titleZh: title,
      descZh: desc,
      rewardTickets: reward,
      progress: progress > target ? target : progress,
      target: target,
      completed: completed,
      claimed: claimedAt.isNotEmpty,
      claimedAt: claimedAt,
    );
  }

  return [
    make(
      id: 'daily_checkin',
      title: '温室晨间巡礼',
      desc: '每日进入轻芽温室签到巡查，领取今日花种券',
      reward: 1,
      progress: 1,
      target: 1,
      completed: true,
    ),
    make(
      id: 'daily_score_150',
      title: '晨露浇灌',
      desc: '今日开发成长分达到 150 分',
      reward: 1,
      progress: score,
      target: 150,
      completed: score >= 150,
    ),
    make(
      id: 'daily_score_500',
      title: '繁枝盛叶',
      desc: '今日开发成长分达到 500 分',
      reward: 1,
      progress: score,
      target: 500,
      completed: score >= 500,
    ),
    make(
      id: 'daily_score_1200',
      title: '满园芬芳',
      desc: '今日开发成长分达到 1200 分',
      reward: 2,
      progress: score,
      target: 1200,
      completed: score >= 1200,
    ),
    make(
      id: 'daily_care_note',
      title: '手记拾光',
      desc: '在温室手账中为今日花木写下一句成长记录',
      reward: 1,
      progress: hasNote ? 1 : 0,
      target: 1,
      completed: hasNote,
    ),
  ];
}

/// 将任意温室快照按 `sinceDay` 过滤旧历史并叠加抽花记录，重算每日三抽、花种券任务、保底、图鉴、花器与徽章。
LocalLotteryEvaluation evaluateLocalLotteryEpoch(
  SproutGardenSnapshot raw, {
  required String sinceDay,
  required Map<String, List<SproutDayDraw>> existingDraws,
  int? liveTodayScore,
  int? ticketBalance,
  Map<String, String> claimedQuestsToday = const {},
}) {
  final effectiveSince = sinceDay.trim().isEmpty ? raw.today : sinceDay.trim();
  final drawsByDay = <String, List<SproutDayDraw>>{
    for (final e in existingDraws.entries)
      e.key: List<SproutDayDraw>.from(e.value),
  };
  final autoSettled = <SproutDayDraw>[];

  final unlocked = <SproutVariety>{};
  final recent = <SproutVariety>[];
  final counts = <SproutVariety, int>{};
  final firstDay = <SproutVariety, String>{};
  final lastDay = <SproutVariety, String>{};

  var pityCount = 0;
  var pityBeforeNext = 0;
  var unlockedBeforeNext = <SproutVariety>{};
  var recentBeforeNext = <SproutVariety>[];
  var sameDayBeforeNext = <SproutVariety>[];

  var totalBlooms = 0;
  var totalActiveDays = 0;
  var totalScore = 0;
  var bestDayScore = 0;
  var bestDay = '';

  String firstBloomDay = '';
  String streak7Day = '';
  String garden30Day = '';
  String forest100Day = '';
  String cacheMasterDay = '';
  String multiDeviceDay = '';
  String multiAgentDay = '';
  String goldenBloomDay = '';

  var runningStreak = 0;
  var longestStreak = 0;
  DateTime? prevActiveDate;
  final activeDaySet = <String>{};

  void recordDraw(String day, SproutVariety v) {
    if (v.isLegendary) {
      pityCount = 0;
      if (goldenBloomDay.isEmpty) goldenBloomDay = day;
    } else {
      pityCount++;
    }
    unlocked.add(v);
    recent.add(v);
    totalBlooms++;
    counts[v] = (counts[v] ?? 0) + 1;
    firstDay.putIfAbsent(v, () => day);
    lastDay[v] = day;
    if (firstBloomDay.isEmpty) firstBloomDay = day;
    if (totalBlooms >= 30 && garden30Day.isEmpty) garden30Day = day;
    if (totalBlooms >= 100 && forest100Day.isEmpty) forest100Day = day;
  }

  final nextDays = <SproutDaySpecimen>[];
  final sortedInput = List<SproutDaySpecimen>.from(raw.days)
    ..sort((a, b) => a.day.compareTo(b.day));

  for (final sp in sortedInput) {
    if (sp.day.compareTo(effectiveSince) < 0) {
      nextDays.add(
        SproutDaySpecimen(
          day: sp.day,
          score: 0,
          stage: SproutStage.seed,
        ),
      );
      continue;
    }

    final isToday = sp.day == raw.today;
    final dayDraws = List<SproutDayDraw>.from(drawsByDay[sp.day] ?? const [])
      ..sort((a, b) => a.slot.compareTo(b.slot));
    if (dayDraws.length > kSproutMaxStoredDrawsPerDay) {
      dayDraws.removeRange(kSproutMaxStoredDrawsPerDay, dayDraws.length);
    }

    var score = isToday && liveTodayScore != null && liveTodayScore > sp.score
        ? liveTodayScore
        : sp.score;
    if (dayDraws.isNotEmpty) {
      final floor = sproutThresholdForSlot(
        math.min(dayDraws.length, kSproutMaxDailyDraws),
      );
      if (score < floor) score = floor;
    }
    var unlockedDraws = sproutUnlockedDrawsFromScore(score);
    if (dayDraws.length > unlockedDraws &&
        dayDraws.length <= kSproutMaxDailyDraws) {
      unlockedDraws = dayDraws.length;
    }

    if (score > 0) {
      totalActiveDays++;
      totalScore += score;
      activeDaySet.add(sp.day);
      final curDate = DateTime.tryParse(sp.day);
      if (curDate != null) {
        if (prevActiveDate != null &&
            curDate.difference(prevActiveDate).inDays == 1) {
          runningStreak++;
        } else {
          runningStreak = 1;
        }
        prevActiveDate = curDate;
      } else {
        runningStreak = 1;
      }
      if (runningStreak > longestStreak) {
        longestStreak = runningStreak;
      }
      if (runningStreak >= 7 && streak7Day.isEmpty) {
        streak7Day = sp.day;
      }
      if (score > bestDayScore) {
        bestDayScore = score;
        bestDay = sp.day;
      }
      if (cacheMasterDay.isEmpty &&
          (sp.cacheHitRate ?? 0) >= 0.75 &&
          sp.realUsage >= 10000000) {
        cacheMasterDay = sp.day;
      }
      if (multiDeviceDay.isEmpty && sp.machineCount >= 2) {
        multiDeviceDay = sp.day;
      }
      if (multiAgentDay.isEmpty && sp.agentCount >= 2) {
        multiAgentDay = sp.day;
      }
    }

    final sameDayVarieties = <SproutVariety>[];
    for (final d in dayDraws) {
      recordDraw(sp.day, d.variety);
      sameDayVarieties.add(d.variety);
    }

  final activePool = raw.profile.drawPool;
  if (!isToday && dayDraws.length < unlockedDraws) {
      for (var slot = dayDraws.length + 1; slot <= unlockedDraws; slot++) {
        final seed = sp.day.codeUnits.fold<int>(17, (h, c) => h * 31 + c) ^
            ((totalBlooms + slot) * 131);
        final rng = math.Random(seed);
        final picked = drawLotteryVariety(
          pityCount: pityCount,
          unlocked: unlocked,
          recentVarieties: recent,
          sameDayUsed: sameDayVarieties,
          affinityTraits: sp.traits,
          drawSlot: slot,
          pool: activePool,
          nextUnitRandom: rng.nextDouble,
        );
        final settled = SproutDayDraw(
          day: sp.day,
          slot: slot,
          variety: picked.variety,
          isPity: picked.isPity,
          drawnAt: '${sp.day}T23:59:${(50 + slot).toString().padLeft(2, '0')}Z',
        );
        dayDraws.add(settled);
        autoSettled.add(settled);
        recordDraw(sp.day, settled.variety);
        sameDayVarieties.add(settled.variety);
      }
      drawsByDay[sp.day] = dayDraws;
    }

    if (isToday) {
      pityBeforeNext = pityCount;
      unlockedBeforeNext = Set<SproutVariety>.from(unlocked);
      recentBeforeNext = List<SproutVariety>.from(recent);
      sameDayBeforeNext = List<SproutVariety>.from(sameDayVarieties);
    }

    final drawsRemaining = math.max(0, unlockedDraws - dayDraws.length);
    final primary = pickPrimaryDayDraw(dayDraws);
    final variety = primary?.variety;
    final isPity = dayDraws.any((d) => d.isPity);
    final hasLegendary = dayDraws.any((d) => d.variety.isLegendary);
    final drawPending = isToday && drawsRemaining > 0;
    var stage = SproutStage.fromScore(score);
    if (variety != null) {
      stage = SproutStage.bloom;
    } else if (drawPending) {
      stage = SproutStage.flourish;
    }
    var harvestedAt = sp.harvestedAt;
    if (variety != null && harvestedAt.isEmpty) {
      harvestedAt = primary!.drawnAt;
    } else if (variety == null) {
      harvestedAt = '';
    }

    nextDays.add(
      SproutDaySpecimen(
        day: sp.day,
        score: score,
        stage: stage,
        variety: variety,
        draws: List<SproutDayDraw>.unmodifiable(dayDraws),
        drawCount: dayDraws.length,
        drawsUnlocked: unlockedDraws,
        drawsRemaining: drawsRemaining,
        traits: sp.traits,
        drawPending: drawPending,
        isPity: isPity,
        realUsage: sp.realUsage,
        eventCount: sp.eventCount,
        sessionCount: sp.sessionCount,
        cacheHitRate: sp.cacheHitRate,
        reasoningTokens: sp.reasoningTokens,
        machineCount: sp.machineCount,
        agentCount: sp.agentCount,
        topAgent: sp.topAgent,
        topProject: sp.topProject,
        isRecord: hasLegendary,
        note: sp.note,
        harvestedAt: harvestedAt,
        pinned: variety != null && sp.pinned,
      ),
    );
  }

  var currentStreak = 0;
  final todayDate = DateTime.tryParse(raw.today);
  if (todayDate != null) {
    String fmt(DateTime d) =>
        '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    var cursor = todayDate;
    if (!activeDaySet.contains(fmt(cursor))) {
      cursor = cursor.subtract(const Duration(days: 1));
    }
    while (activeDaySet.contains(fmt(cursor))) {
      currentStreak++;
      cursor = cursor.subtract(const Duration(days: 1));
    }
  }

  final (treeLevel, treeTitle, nextLevelBlooms) = _resolveTreeTier(totalBlooms);

  final themeUnlockedCounts = <SproutTheme, int>{
    SproutTheme.classic: 0,
    SproutTheme.cnTraditional: 0,
  };
  for (final v in unlocked) {
    themeUnlockedCounts[v.theme] = (themeUnlockedCounts[v.theme] ?? 0) + 1;
  }

  bool isPotUnlocked(SproutPot p) {
    final prog = p.isThemeVarietyUnlock
        ? (themeUnlockedCounts[p.theme] ?? 0)
        : totalBlooms;
    return prog >= p.requiredBlooms;
  }

  var equippedPot = raw.profile.equippedPot;
  if (!isPotUnlocked(equippedPot)) {
    equippedPot = SproutPot.terracotta;
  }
  final pots = [
    for (final p in SproutPot.values)
      SproutPotStatus(
        pot: p,
        requiredBlooms: p.requiredBlooms,
        unlockKind: p.isThemeVarietyUnlock ? 'theme_varieties' : 'blooms',
        progress: math.min(
          p.isThemeVarietyUnlock
              ? (themeUnlockedCounts[p.theme] ?? 0)
              : totalBlooms,
          p.requiredBlooms,
        ),
        target: p.requiredBlooms,
        unlocked: isPotUnlocked(p),
        equipped: p == equippedPot,
      ),
  ];

  (int, int, String) evalSetBadge(List<SproutVariety> req) {
    var prog = 0;
    var latest = '';
    for (final v in req) {
      if (unlocked.contains(v)) {
        prog++;
        final fd = firstDay[v] ?? '';
        if (fd.compareTo(latest) > 0) latest = fd;
      }
    }
    return (prog, req.length, prog >= req.length ? latest : '');
  }

  final (cnGentP, cnGentT, cnGentD) = evalSetBadge(kCnGentlemenVarieties);
  final (cnYuP, cnYuT, cnYuD) = evalSetBadge(kCnYutangVarieties);
  final (cnTopP, cnTopT, cnTopD) = evalSetBadge(kCnTopTenVarieties);
  final (cn12P, cn12T, cn12D) = evalSetBadge(kCnTwelveGodsVarieties);
  final (cnFullP, cnFullT, cnFullD) = evalSetBadge(kCnTraditionalAllVarieties);

  final badgeDefs = <(SproutBadgeKind, int, int, String)>[
    (SproutBadgeKind.firstBloom, math.min(totalBlooms, 1), 1, firstBloomDay),
    (SproutBadgeKind.streak7, math.min(longestStreak, 7), 7, streak7Day),
    (SproutBadgeKind.garden30, math.min(totalBlooms, 30), 30, garden30Day),
    (SproutBadgeKind.forest100, math.min(totalBlooms, 100), 100, forest100Day),
    (
      SproutBadgeKind.cacheMaster,
      cacheMasterDay.isNotEmpty ? 1 : 0,
      1,
      cacheMasterDay,
    ),
    (
      SproutBadgeKind.multiDevice,
      multiDeviceDay.isNotEmpty ? 1 : 0,
      1,
      multiDeviceDay,
    ),
    (
      SproutBadgeKind.multiAgent,
      multiAgentDay.isNotEmpty ? 1 : 0,
      1,
      multiAgentDay,
    ),
    (
      SproutBadgeKind.recordBreaker,
      goldenBloomDay.isNotEmpty ? 1 : 0,
      1,
      goldenBloomDay,
    ),
    (SproutBadgeKind.cnGentlemen, cnGentP, cnGentT, cnGentD),
    (SproutBadgeKind.cnYutang, cnYuP, cnYuT, cnYuD),
    (SproutBadgeKind.cnTopTen, cnTopP, cnTopT, cnTopD),
    (SproutBadgeKind.cnTwelveGods, cn12P, cn12T, cn12D),
    (SproutBadgeKind.cnFullAlmanac, cnFullP, cnFullT, cnFullD),
  ];

  var featuredBadge = raw.profile.featuredBadge;
  var featuredValid = false;
  final badges = <SproutBadgeStatus>[];
  for (final (kind, prog, target, uDay) in badgeDefs) {
    final isUnlocked = prog >= target;
    if (isUnlocked && featuredBadge == kind) {
      featuredValid = true;
    }
    badges.add(
      SproutBadgeStatus(
        badge: kind,
        unlocked: isUnlocked,
        progress: prog,
        target: target,
        unlockedDay: uDay,
        featured: isUnlocked && featuredBadge == kind,
      ),
    );
  }
  if (!featuredValid) {
    featuredBadge = null;
  }

  final todayDraws = List<SproutDayDraw>.from(drawsByDay[raw.today] ?? const [])
    ..sort((a, b) => a.slot.compareTo(b.slot));
  final todayPrimary = pickPrimaryDayDraw(todayDraws);
  final todaySpec = nextDays.isNotEmpty
      ? nextDays.lastWhere(
          (d) => d.day == raw.today,
          orElse: () => nextDays.last,
        )
      : null;
  final todayScore = todaySpec?.score ?? 0;
  var todayUnlocked = sproutUnlockedDrawsFromScore(todayScore);
  if (todayDraws.length > todayUnlocked &&
      todayDraws.length <= kSproutMaxDailyDraws) {
    todayUnlocked = todayDraws.length;
  }
  final todayRemaining = math.max(0, todayUnlocked - todayDraws.length);
  final effectiveTickets = math.max(0, ticketBalance ?? raw.profile.ticketBalance);
  final availableDraws = todayRemaining + effectiveTickets;
  final canDrawToday = availableDraws > 0;
  final dailyQuests = buildDailySproutQuests(
    todaySpec: todaySpec,
    claimedQuests: claimedQuestsToday,
  );
  final claimableQuests = dailyQuests.where((q) => q.canClaim).length;
  final remToPity = (kSproutLotteryPityTarget - pityCount)
      .clamp(1, kSproutLotteryPityTarget);

  final activePool = raw.profile.drawPool;
  final lottery = SproutLotteryStatus(
    version: 3,
    sinceDay: effectiveSince,
    activePool: activePool,
    pityCount: pityCount,
    pityTarget: kSproutLotteryPityTarget,
    remainingToPity: remToPity,
    maxDrawsPerDay: kSproutMaxDailyDraws,
    drawThresholds: kSproutDrawThresholds,
    todayDrawsUnlocked: todayUnlocked,
    todayDrawsUsed: todayDraws.length,
    todayDrawsRemaining: todayRemaining,
    ticketBalance: effectiveTickets,
    availableDraws: availableDraws,
    claimableQuestCount: claimableQuests,
    nextDrawScore: sproutNextDrawThreshold(todayScore),
    todayDraws: List<SproutDayDraw>.unmodifiable(todayDraws),
    canDrawToday: canDrawToday,
    drawnToday: todayDraws.isNotEmpty,
    todayVariety: todayPrimary?.variety,
    todayIsPity: todayDraws.any((d) => d.isPity),
  );

  final poolLegendaries = sproutLegendariesForPool(activePool);
  final missingLegendaries = [
    for (final leg in poolLegendaries)
      if (!unlockedBeforeNext.contains(leg)) leg,
  ];
  final nextPityTarget = missingLegendaries.isNotEmpty
      ? missingLegendaries.first
      : (poolLegendaries.isNotEmpty ? poolLegendaries.last : SproutVariety.aurora);
  final pityGuaranteedLabel = missingLegendaries.isNotEmpty
      ? '「${missingLegendaries.first.labelZh}」'
      : '当前池传说典藏品种';

  final nextSlot = lottery.nextDrawSlot;
  final nextBonus = sproutDrawBonusMultiplier(nextSlot);
  final bonusSuffix =
      nextBonus > 1.0 ? '（稀有与传说 ${nextBonus.toStringAsFixed(1)}×）' : '';

  final String hintZh;
  if (canDrawToday) {
    hintZh = remToPity <= 1
        ? '今日养分已达标，本次触发典藏保底，必出$pityGuaranteedLabel'
        : '可抽取今日第 $nextSlot 朵花$bonusSuffix（距典藏保底还差 $remToPity 抽）';
  } else if (todayDraws.length >= kSproutMaxDailyDraws) {
    hintZh =
        '今日 $kSproutMaxDailyDraws 抽已全部完成（典藏保底 $pityCount/$kSproutLotteryPityTarget）';
  } else {
    final target = sproutThresholdForSlot(nextSlot);
    final remain = (target - todayScore).clamp(1, target);
    hintZh = todayScore <= 0
        ? '满 150 分即可抽取第 1 朵花，每日最多 $kSproutMaxDailyDraws 抽（典藏保底 $pityCount/$kSproutLotteryPityTarget）'
        : '再添 $remain 分即可解锁第 $nextSlot 抽$bonusSuffix';
  }

  final unlockedPotSet = {
    for (final p in pots)
      if (p.unlocked) p.pot,
  };
  final sanitizedSlots = <SproutShowcaseSlot>[];
  final seenSlotKeys = <String>{};
  for (final slot in raw.profile.showcaseSlots) {
    if (sanitizedSlots.length >= kSproutMaxShowcaseSlots) break;
    if (slot.day.isEmpty || slot.day.compareTo(effectiveSince) < 0) continue;
    if (!seenSlotKeys.add(slot.identityKey)) continue;
    final pot =
        (slot.pot != null && unlockedPotSet.contains(slot.pot)) ? slot.pot : null;
    sanitizedSlots.add(
      SproutShowcaseSlot(
        day: slot.day,
        drawSlot: slot.drawSlot,
        pot: pot,
      ),
    );
  }

  final localTraits = _buildLocalTodayTraitProgress(todaySpec, currentStreak, activePool);
  final qualifyingTraitKeys = {
    for (final t in localTraits)
      if (t.qualified) t.variety.affinityTraitKey ?? t.variety.slug,
  };
  final qualifying = <SproutVariety>[
    for (final v in SproutVariety.values)
      if (activePool.containsVariety(v) &&
          (qualifyingTraitKeys.contains(v.slug) ||
              (v.affinityTraitKey != null &&
                  qualifyingTraitKeys.contains(v.affinityTraitKey))))
        v,
  ];

  final garden = SproutGardenSnapshot(
    today: raw.today,
    windowDays: raw.windowDays,
    summary: SproutGardenSummary(
      totalBlooms: totalBlooms,
      totalActiveDays: totalActiveDays,
      totalScore: totalScore,
      currentStreak: currentStreak,
      longestStreak: longestStreak,
      bestDayScore: bestDayScore,
      bestDay: bestDay,
      treeLevel: treeLevel,
      treeTitle: treeTitle,
      nextLevelBlooms: nextLevelBlooms,
    ),
    profile: SproutProfile(
      equippedPot: equippedPot,
      featuredBadge: featuredBadge,
      drawPool: activePool,
      showcaseSlots: List<SproutShowcaseSlot>.unmodifiable(sanitizedSlots),
      ticketBalance: effectiveTickets,
      sinceDay: effectiveSince,
      updatedAt: raw.profile.updatedAt,
    ),
    lottery: lottery,
    dailyQuests: List<SproutDailyQuest>.unmodifiable(dailyQuests),
    todayForecast: SproutTodayForecast(
      candidateVariety: canDrawToday && remToPity <= 1 ? nextPityTarget : null,
      qualifyingVarieties: qualifying,
      hintZh: hintZh,
      traits: localTraits,
    ),
    days: nextDays,
    almanac: [
      for (final v in SproutVariety.values)
        SproutVarietyProgress(
          variety: v,
          unlocked: (counts[v] ?? 0) > 0,
          count: counts[v] ?? 0,
          firstDay: firstDay[v] ?? '',
          lastDay: lastDay[v] ?? '',
        ),
    ],
    pots: pots,
    badges: badges,
  );

  return LocalLotteryEvaluation(
    garden: garden,
    autoSettled: autoSettled,
    pityBeforeNext: pityBeforeNext,
    unlockedBeforeNext: unlockedBeforeNext,
    recentBeforeNext: recentBeforeNext,
    sameDayBeforeNext: sameDayBeforeNext,
  );
}

(int, String, int) _resolveTreeTier(int blooms) {
  if (blooms >= 100) return (6, '常青森林', 0);
  if (blooms >= 60) return (5, '繁花庭院', 100);
  if (blooms >= 30) return (4, '青木花房', 60);
  if (blooms >= 15) return (3, '温室主理人', 30);
  if (blooms >= 5) return (2, '新叶园丁', 15);
  return (1, '萌芽见习', 5);
}

SproutVariety _traitVarietyForPool(SproutVariety classic, SproutDrawPool pool) {
  if (pool != SproutDrawPool.cnTraditional) return classic;
  return switch (classic) {
    SproutVariety.frost => SproutVariety.cnNarcissus,
    SproutVariety.twin => SproutVariety.cnPomegranate,
    SproutVariety.cloud => SproutVariety.cnHibiscus,
    SproutVariety.amber => SproutVariety.cnChrysanthemum,
    SproutVariety.sakura => SproutVariety.cnAzalea,
    SproutVariety.wisteria => SproutVariety.cnOsmanthus,
    SproutVariety.dew => SproutVariety.cnApricot,
    SproutVariety.moonlight => SproutVariety.cnWintersweet,
    SproutVariety.lotus => SproutVariety.cnOrchid,
    _ => classic,
  };
}

List<SproutTraitProgress> _buildLocalTodayTraitProgress(
  SproutDaySpecimen? today,
  int streakDays,
  SproutDrawPool activePool,
) {
  if (today == null || today.score <= 0) return const [];
  final traits = <SproutTraitProgress>[];
  if (today.cacheHitRate != null && today.realUsage > 0) {
    final rate = today.cacheHitRate!;
    final qualified = rate >= 0.75 && today.realUsage >= 10000000;
    final ratio = math.min(
      (rate / 0.75).clamp(0.0, 1.0),
      (today.realUsage / 10000000.0).clamp(0.0, 1.0),
    );
    traits.add(
      SproutTraitProgress(
        variety: _traitVarietyForPool(SproutVariety.frost, activePool),
        labelZh: '高缓存命中',
        currentText: '缓存 ${(rate * 100).round()}% / 75%',
        ratio: qualified ? 1.0 : ratio,
        qualified: qualified,
      ),
    );
  }
  if (today.agentCount > 0) {
    traits.add(
      SproutTraitProgress(
        variety: _traitVarietyForPool(SproutVariety.twin, activePool),
        labelZh: '多工具协同',
        currentText: '${today.agentCount} / 2 工具',
        ratio: (today.agentCount / 2.0).clamp(0.0, 1.0),
        qualified: today.agentCount >= 2,
      ),
    );
  }
  if (today.machineCount > 0) {
    traits.add(
      SproutTraitProgress(
        variety: _traitVarietyForPool(SproutVariety.cloud, activePool),
        labelZh: '多端接力',
        currentText: '${today.machineCount} / 2 设备',
        ratio: (today.machineCount / 2.0).clamp(0.0, 1.0),
        qualified: today.machineCount >= 2,
      ),
    );
  }
  if (today.reasoningTokens > 0) {
    final qualified = today.reasoningTokens >= 20000;
    traits.add(
      SproutTraitProgress(
        variety: _traitVarietyForPool(SproutVariety.amber, activePool),
        labelZh: '深度推演',
        currentText: '推理 ${today.reasoningTokens ~/ 1000}k / 20k',
        ratio: (today.reasoningTokens / 20000.0).clamp(0.0, 1.0),
        qualified: qualified,
      ),
    );
  }
  if (today.sessionCount > 0) {
    traits.add(
      SproutTraitProgress(
        variety: _traitVarietyForPool(SproutVariety.sakura, activePool),
        labelZh: '顺滑多轮',
        currentText: '${today.sessionCount} / 4 会话',
        ratio: (today.sessionCount / 4.0).clamp(0.0, 1.0),
        qualified: today.sessionCount >= 4,
      ),
    );
  }
  if (streakDays > 0) {
    traits.add(
      SproutTraitProgress(
        variety: _traitVarietyForPool(SproutVariety.wisteria, activePool),
        labelZh: '连续活跃',
        currentText: '连击 $streakDays / 3 天',
        ratio: (streakDays / 3.0).clamp(0.0, 1.0),
        qualified: streakDays >= 3,
      ),
    );
  }
  traits.sort((a, b) {
    if (a.qualified != b.qualified) return a.qualified ? -1 : 1;
    return b.ratio.compareTo(a.ratio);
  });
  return traits;
}

/// 构造演示模式下的轻芽温室（今日 620 分直接解锁 2/3 抽，可连续体验抽花仪式与 1.2× 加成）。
SproutGardenSnapshot buildDemoSproutGarden([DateTime? nowOverride]) {
  final now = nowOverride ?? DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  String fmtDay(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  final todayStr = fmtDay(today);
  final days = <SproutDaySpecimen>[];
  for (var offset = 89; offset >= 1; offset--) {
    final d = today.subtract(Duration(days: offset));
    days.add(
      SproutDaySpecimen(
        day: fmtDay(d),
        score: 0,
        stage: SproutStage.seed,
      ),
    );
  }
  days.add(
    SproutDaySpecimen(
      day: todayStr,
      score: 620,
      stage: SproutStage.flourish,
      drawPending: true,
      drawsUnlocked: 2,
      drawsRemaining: 2,
      traits: const [SproutVariety.twin, SproutVariety.frost],
      realUsage: 185000000,
      eventCount: 240,
      sessionCount: 9,
      cacheHitRate: 0.84,
      reasoningTokens: 480000,
      machineCount: 1,
      agentCount: 2,
      topAgent: 'claude',
      topProject: 'agent-status',
    ),
  );

  final seedSnap = SproutGardenSnapshot(
    today: todayStr,
    windowDays: 90,
    summary: const SproutGardenSummary(
      totalBlooms: 0,
      totalActiveDays: 1,
      totalScore: 620,
      currentStreak: 1,
      longestStreak: 1,
      bestDayScore: 620,
      bestDay: '',
      treeLevel: 1,
      treeTitle: '萌芽见习',
      nextLevelBlooms: 5,
    ),
    profile: SproutProfile(
      equippedPot: SproutPot.terracotta,
      ticketBalance: 3,
      sinceDay: todayStr,
    ),
    todayForecast: const SproutTodayForecast(),
    days: days,
    almanac: const [],
    pots: const [],
    badges: const [],
  );

  return evaluateLocalLotteryEpoch(
    seedSnap,
    sinceDay: todayStr,
    existingDraws: const {},
  ).garden;
}

int _asInt(dynamic v, {int fallback = 0}) {
  if (v is int) return v;
  if (v is num) return v.round();
  if (v is String) return int.tryParse(v) ?? fallback;
  return fallback;
}

double? _asDouble(dynamic v) {
  if (v == null) return null;
  if (v is double) return v;
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v);
  return null;
}

DateTime? _parseTime(dynamic v) {
  if (v == null) return null;
  return DateTime.tryParse('$v');
}
