import 'dart:math' as math;

import 'sprout_growth.dart';

/// 传说典藏（鎏金繁花 / 极光星兰）保底抽数。
const int kSproutLotteryPityTarget = 10;

const List<SproutVariety> kSproutLegendaryPool = [
  SproutVariety.golden,
  SproutVariety.aurora,
];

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

/// 服务端双端同步的装扮与起算日期配置。
class SproutProfile {
  const SproutProfile({
    this.equippedPot = SproutPot.terracotta,
    this.featuredBadge,
    this.sinceDay = '',
    this.updatedAt,
  });

  final SproutPot equippedPot;
  final SproutBadgeKind? featuredBadge;
  final String sinceDay;
  final DateTime? updatedAt;

  SproutProfile copyWith({
    SproutPot? equippedPot,
    SproutBadgeKind? featuredBadge,
    bool clearBadge = false,
    String? sinceDay,
    DateTime? updatedAt,
  }) {
    return SproutProfile(
      equippedPot: equippedPot ?? this.equippedPot,
      featuredBadge: clearBadge ? null : (featuredBadge ?? this.featuredBadge),
      sinceDay: sinceDay ?? this.sinceDay,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  factory SproutProfile.fromJson(Map<String, dynamic> json) {
    return SproutProfile(
      equippedPot: SproutPot.fromSlug(json['equipped_pot'] as String?),
      featuredBadge: SproutBadgeKind.fromSlug(json['featured_badge'] as String?),
      sinceDay: '${json['since_day'] ?? ''}'.trim(),
      updatedAt: _parseTime(json['updated_at']),
    );
  }
}

/// 单日满 260 分后的抽花记录。
class SproutDayDraw {
  const SproutDayDraw({
    required this.day,
    required this.variety,
    this.isPity = false,
    this.drawnAt = '',
  });

  final String day;
  final SproutVariety variety;
  final bool isPity;
  final String drawnAt;

  Map<String, dynamic> toJson() => {
        'day': day,
        'variety': variety.slug,
        'is_pity': isPity,
        'drawn_at': drawnAt,
      };

  factory SproutDayDraw.fromJson(Map<String, dynamic> json) {
    return SproutDayDraw(
      day: '${json['day'] ?? ''}',
      variety: SproutVariety.fromSlug(json['variety'] as String?) ??
          SproutVariety.sunny,
      isPity: json['is_pity'] == true,
      drawnAt: '${json['drawn_at'] ?? ''}',
    );
  }
}

/// 每日抽花资格与 10 抽典藏保底状态。
class SproutLotteryStatus {
  const SproutLotteryStatus({
    this.version = 0,
    this.sinceDay = '',
    this.pityCount = 0,
    this.pityTarget = kSproutLotteryPityTarget,
    this.remainingToPity = kSproutLotteryPityTarget,
    this.canDrawToday = false,
    this.drawnToday = false,
    this.todayVariety,
    this.todayIsPity = false,
  });

  final int version;
  final String sinceDay;
  final int pityCount;
  final int pityTarget;
  final int remainingToPity;
  final bool canDrawToday;
  final bool drawnToday;
  final SproutVariety? todayVariety;
  final bool todayIsPity;

  double get pityProgress =>
      pityTarget <= 0 ? 0.0 : (pityCount / pityTarget).clamp(0.0, 1.0);

  factory SproutLotteryStatus.fromJson(Map<String, dynamic> json) {
    final pityCount = _asInt(json['pity_count']);
    final pityTarget = _asInt(
      json['pity_target'],
      fallback: kSproutLotteryPityTarget,
    );
    final rem = _asInt(
      json['remaining_to_pity'],
      fallback: (pityTarget - pityCount).clamp(1, pityTarget),
    );
    return SproutLotteryStatus(
      version: _asInt(json['version']),
      sinceDay: '${json['since_day'] ?? ''}'.trim(),
      pityCount: pityCount,
      pityTarget: pityTarget,
      remainingToPity: rem < 1 ? 1 : rem,
      canDrawToday: json['can_draw_today'] == true,
      drawnToday: json['drawn_today'] == true,
      todayVariety: SproutVariety.fromSlug(json['today_variety'] as String?),
      todayIsPity: json['today_is_pity'] == true,
    );
  }
}

/// 单次抽取今日花朵的揭晓结果。
class SproutDrawResult {
  const SproutDrawResult({
    required this.day,
    required this.variety,
    required this.isNewVariety,
    required this.isPity,
    required this.pityCount,
    required this.pityTarget,
    required this.garden,
  });

  final String day;
  final SproutVariety variety;
  final bool isNewVariety;
  final bool isPity;
  final int pityCount;
  final int pityTarget;
  final SproutGardenSnapshot garden;

  factory SproutDrawResult.fromJson(Map<String, dynamic> json) {
    return SproutDrawResult(
      day: '${json['day'] ?? ''}',
      variety: SproutVariety.fromSlug(json['variety'] as String?) ??
          SproutVariety.sunny,
      isNewVariety: json['is_new_variety'] == true,
      isPity: json['is_pity'] == true,
      pityCount: _asInt(json['pity_count']),
      pityTarget: _asInt(
        json['pity_target'],
        fallback: kSproutLotteryPityTarget,
      ),
      garden: SproutGardenSnapshot.fromJson(
        (json['garden'] as Map<String, dynamic>?) ?? const {},
      ),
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

  bool get isBloom => stage == SproutStage.bloom;
  bool get isHarvested => harvestedAt.isNotEmpty;
  bool get isPinned => pinned;

  String get displayName {
    if (drawPending) return '今日花朵待抽取';
    if (isBloom && variety != null) return variety!.labelZh;
    return stage.labelZh;
  }

  SproutDaySpecimen copyWith({
    SproutStage? stage,
    SproutVariety? variety,
    bool clearVariety = false,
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
    final rawTraits = (json['traits'] as List? ?? const []);
    final traits = <SproutVariety>[];
    for (final item in rawTraits) {
      final v = SproutVariety.fromSlug('$item');
      if (v != null) traits.add(v);
    }
    return SproutDaySpecimen(
      day: '${json['day'] ?? ''}',
      score: _asInt(json['score']),
      stage: SproutStage.fromSlug('${json['stage'] ?? 'seed'}'),
      variety: SproutVariety.fromSlug(json['variety'] as String?),
      traits: traits,
      drawPending: json['draw_pending'] == true,
      isPity: json['is_pity'] == true,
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
      harvestedAt: '${json['harvested_at'] ?? ''}',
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

/// 花盆解锁与装备状态。
class SproutPotStatus {
  const SproutPotStatus({
    required this.pot,
    required this.requiredBlooms,
    required this.unlocked,
    required this.equipped,
  });

  final SproutPot pot;
  final int requiredBlooms;
  final bool unlocked;
  final bool equipped;

  SproutPotStatus copyWith({bool? equipped}) {
    return SproutPotStatus(
      pot: pot,
      requiredBlooms: requiredBlooms,
      unlocked: unlocked,
      equipped: equipped ?? this.equipped,
    );
  }

  factory SproutPotStatus.fromJson(Map<String, dynamic> json) {
    final pot = SproutPot.fromSlug(json['id'] as String?);
    return SproutPotStatus(
      pot: pot,
      requiredBlooms: _asInt(
        json['required_blooms'],
        fallback: pot.requiredBlooms,
      ),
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
  final SproutTodayForecast todayForecast;
  final List<SproutDaySpecimen> days;
  final List<SproutVarietyProgress> almanac;
  final List<SproutPotStatus> pots;
  final List<SproutBadgeStatus> badges;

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
    return blooms.take(5).toList();
  }

  SproutGardenSnapshot withProfile(SproutProfile next) {
    return SproutGardenSnapshot(
      today: today,
      windowDays: windowDays,
      summary: summary,
      profile: next,
      lottery: lottery,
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
    return SproutGardenSnapshot(
      today: today,
      windowDays: windowDays,
      summary: summary,
      profile: profile,
      lottery: lottery,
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

/// 本地抽花与起算日重算结果（供演示模式及未升级 v1 服务端无缝切换使用）。
class LocalLotteryEvaluation {
  const LocalLotteryEvaluation({
    required this.garden,
    required this.autoSettled,
    required this.pityBeforeToday,
    required this.unlockedBeforeToday,
    required this.recentBeforeToday,
  });

  final SproutGardenSnapshot garden;
  final List<SproutDayDraw> autoSettled;
  final int pityBeforeToday;
  final Set<SproutVariety> unlockedBeforeToday;
  final List<SproutVariety> recentBeforeToday;
}

/// 按抽花权重 + 10 抽双传说硬保底（优先补齐未解锁传说）+ 新品种加成 + 防连续重复抽取一株花朵。
({SproutVariety variety, bool isPity}) drawLotteryVariety({
  required int pityCount,
  required Set<SproutVariety> unlocked,
  required List<SproutVariety> recentVarieties,
  required List<SproutVariety> affinityTraits,
  required double Function() nextUnitRandom,
}) {
  if (pityCount + 1 >= kSproutLotteryPityTarget) {
    final missing = [
      for (final leg in kSproutLegendaryPool)
        if (!unlocked.contains(leg)) leg,
    ];
    if (missing.isNotEmpty) {
      return (variety: missing.first, isPity: true);
    }
    final pickIdx = nextUnitRandom().clamp(0.0, 0.9999999) < 0.5 ? 0 : 1;
    return (variety: kSproutLegendaryPool[pickIdx], isPity: true);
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
  };

  final recentBlocked = <SproutVariety>{};
  for (var i = recentVarieties.length - 1;
      i >= 0 && recentBlocked.length < 2;
      i--) {
    final v = recentVarieties[i];
    if (!v.isLegendary) {
      recentBlocked.add(v);
    }
  }
  final affinitySet = affinityTraits.toSet();

  List<({SproutVariety v, double w})> buildPool({required bool ignoreBlock}) {
    final pool = <({SproutVariety v, double w})>[];
    for (final v in SproutVariety.values) {
      if (!ignoreBlock && !v.isLegendary && recentBlocked.contains(v)) {
        continue;
      }
      var w = baseWeights[v] ?? 70.0;
      if (v.isLegendary) {
        if (pityCount == 7) {
          w = 65;
        } else if (pityCount >= 8) {
          w = 125;
        }
        if (!unlocked.contains(v)) {
          w *= 1.65;
        }
      } else {
        if (!unlocked.contains(v)) {
          w *= 1.85;
        }
        if (affinitySet.contains(v)) {
          w *= 1.25;
        }
      }
      pool.add((v: v, w: w));
    }
    return pool;
  }

  var pool = buildPool(ignoreBlock: false);
  if (pool.isEmpty) {
    pool = buildPool(ignoreBlock: true);
  }
  final totalW = pool.fold<double>(0, (s, e) => s + e.w);
  final roll = nextUnitRandom().clamp(0.0, 0.9999999) * totalW;
  var acc = 0.0;
  for (final item in pool) {
    acc += item.w;
    if (roll < acc) {
      return (variety: item.v, isPity: false);
    }
  }
  return (variety: pool.last.v, isPity: false);
}

/// 将任意温室快照按 `sinceDay` 过滤旧历史并叠加抽花记录，重算保底、图鉴、花器与徽章。
LocalLotteryEvaluation evaluateLocalLotteryEpoch(
  SproutGardenSnapshot raw, {
  required String sinceDay,
  required Map<String, SproutDayDraw> existingDraws,
  int? liveTodayScore,
}) {
  final effectiveSince = sinceDay.trim().isEmpty ? raw.today : sinceDay.trim();
  final draws = Map<String, SproutDayDraw>.from(existingDraws);
  final autoSettled = <SproutDayDraw>[];

  final unlocked = <SproutVariety>{};
  final recent = <SproutVariety>[];
  final counts = <SproutVariety, int>{};
  final firstDay = <SproutVariety, String>{};
  final lastDay = <SproutVariety, String>{};

  var pityCount = 0;
  var pityBeforeToday = 0;
  var unlockedBeforeToday = <SproutVariety>{};
  var recentBeforeToday = <SproutVariety>[];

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
    final score = isToday && liveTodayScore != null && liveTodayScore > sp.score
        ? liveTodayScore
        : sp.score;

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

    if (isToday) {
      pityBeforeToday = pityCount;
      unlockedBeforeToday = Set<SproutVariety>.from(unlocked);
      recentBeforeToday = List<SproutVariety>.from(recent);
    }

    var stage = SproutStage.fromScore(score);
    SproutVariety? variety;
    var drawPending = false;
    var isPity = false;
    var harvestedAt = sp.harvestedAt;

    if (score >= 260) {
      var draw = draws[sp.day];
      if (draw == null && !isToday) {
        // 过去达标但未点击抽花的自然日自动结算，确保不漏计数
        final seed = sp.day.codeUnits.fold<int>(17, (h, c) => h * 31 + c) ^
            (pityCount * 131);
        final rng = math.Random(seed);
        final picked = drawLotteryVariety(
          pityCount: pityCount,
          unlocked: unlocked,
          recentVarieties: recent,
          affinityTraits: sp.traits,
          nextUnitRandom: rng.nextDouble,
        );
        draw = SproutDayDraw(
          day: sp.day,
          variety: picked.variety,
          isPity: picked.isPity,
          drawnAt: '${sp.day}T23:59:00Z',
        );
        draws[sp.day] = draw;
        autoSettled.add(draw);
      }

      if (draw != null) {
        stage = SproutStage.bloom;
        variety = draw.variety;
        isPity = draw.isPity;
        if (harvestedAt.isEmpty) {
          harvestedAt = draw.drawnAt;
        }
        if (variety.isLegendary) {
          pityCount = 0;
          if (goldenBloomDay.isEmpty) goldenBloomDay = sp.day;
        } else {
          pityCount++;
        }
        unlocked.add(variety);
        recent.add(variety);
        totalBlooms++;
        counts[variety] = (counts[variety] ?? 0) + 1;
        firstDay.putIfAbsent(variety, () => sp.day);
        lastDay[variety] = sp.day;
        if (firstBloomDay.isEmpty) firstBloomDay = sp.day;
        if (totalBlooms >= 30 && garden30Day.isEmpty) garden30Day = sp.day;
        if (totalBlooms >= 100 && forest100Day.isEmpty) forest100Day = sp.day;
      } else {
        // 今日已满 260 分但尚未抽取：保持满叶待绽状态
        stage = SproutStage.flourish;
        variety = null;
        drawPending = true;
        harvestedAt = '';
      }
    } else {
      variety = null;
      harvestedAt = '';
    }

    nextDays.add(
      SproutDaySpecimen(
        day: sp.day,
        score: score,
        stage: stage,
        variety: variety,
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
        isRecord: variety?.isLegendary == true,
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

  var equippedPot = raw.profile.equippedPot;
  if (totalBlooms < equippedPot.requiredBlooms) {
    equippedPot = SproutPot.terracotta;
  }
  final pots = [
    for (final p in SproutPot.values)
      SproutPotStatus(
        pot: p,
        requiredBlooms: p.requiredBlooms,
        unlocked: totalBlooms >= p.requiredBlooms,
        equipped: p == equippedPot,
      ),
  ];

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

  final todayDraw = draws[raw.today];
  final todaySpec = nextDays.isNotEmpty
      ? nextDays.lastWhere(
          (d) => d.day == raw.today,
          orElse: () => nextDays.last,
        )
      : null;
  final canDrawToday =
      todayDraw == null && (todaySpec?.score ?? 0) >= 260;
  final remToPity = (kSproutLotteryPityTarget - pityCount)
      .clamp(1, kSproutLotteryPityTarget);

  final lottery = SproutLotteryStatus(
    version: 2,
    sinceDay: effectiveSince,
    pityCount: pityCount,
    pityTarget: kSproutLotteryPityTarget,
    remainingToPity: remToPity,
    canDrawToday: canDrawToday,
    drawnToday: todayDraw != null,
    todayVariety: todayDraw?.variety,
    todayIsPity: todayDraw?.isPity ?? false,
  );

  final missingLegendaries = [
    for (final leg in kSproutLegendaryPool)
      if (!unlockedBeforeToday.contains(leg)) leg,
  ];
  final nextPityTarget = missingLegendaries.isNotEmpty
      ? missingLegendaries.first
      : SproutVariety.aurora;
  final pityGuaranteedLabel = missingLegendaries.length == 1
      ? '「${missingLegendaries.first.labelZh}」'
      : (missingLegendaries.length == 2
          ? '「${missingLegendaries.first.labelZh}」'
          : '传说典藏品种（鎏金繁花 / 极光星兰）');

  final hintZh = canDrawToday
      ? (remToPity <= 1
          ? '今日养分已满，本次触发典藏保底，必出$pityGuaranteedLabel'
          : '今日已满 260 分，可抽取今日花朵（距典藏保底还差 $remToPity 抽）')
      : (todayDraw != null
          ? ''
          : ((todaySpec?.score ?? 0) <= 0
              ? '满 260 分即可抽取今日花朵（典藏保底 $pityCount/$kSproutLotteryPityTarget）'
              : '再添 ${(260 - (todaySpec?.score ?? 0)).clamp(1, 260)} 分即可抽取今日花朵'));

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
      sinceDay: effectiveSince,
      updatedAt: raw.profile.updatedAt,
    ),
    lottery: lottery,
    todayForecast: SproutTodayForecast(
      candidateVariety: canDrawToday && remToPity <= 1 ? nextPityTarget : null,
      hintZh: hintZh,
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
    pityBeforeToday: pityBeforeToday,
    unlockedBeforeToday: unlockedBeforeToday,
    recentBeforeToday: recentBeforeToday,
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

/// 构造演示模式下的轻芽温室（从今日全新开始，今日满 260 分可直接体验抽花与保底）。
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
      score: 312,
      stage: SproutStage.flourish,
      drawPending: true,
      traits: const [SproutVariety.twin, SproutVariety.frost],
      realUsage: 48600000,
      eventCount: 46,
      sessionCount: 4,
      cacheHitRate: 0.78,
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
      totalScore: 312,
      currentStreak: 1,
      longestStreak: 1,
      bestDayScore: 312,
      bestDay: '',
      treeLevel: 1,
      treeTitle: '萌芽见习',
      nextLevelBlooms: 5,
    ),
    profile: SproutProfile(
      equippedPot: SproutPot.terracotta,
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
