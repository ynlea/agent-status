import 'sprout_growth.dart';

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

/// 服务端双端同步的装扮配置。
class SproutProfile {
  const SproutProfile({
    this.equippedPot = SproutPot.terracotta,
    this.featuredBadge,
    this.updatedAt,
  });

  final SproutPot equippedPot;
  final SproutBadgeKind? featuredBadge;
  final DateTime? updatedAt;

  SproutProfile copyWith({
    SproutPot? equippedPot,
    SproutBadgeKind? featuredBadge,
    bool clearBadge = false,
    DateTime? updatedAt,
  }) {
    return SproutProfile(
      equippedPot: equippedPot ?? this.equippedPot,
      featuredBadge: clearBadge ? null : (featuredBadge ?? this.featuredBadge),
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  factory SproutProfile.fromJson(Map<String, dynamic> json) {
    return SproutProfile(
      equippedPot: SproutPot.fromSlug(json['equipped_pot'] as String?),
      featuredBadge: SproutBadgeKind.fromSlug(json['featured_badge'] as String?),
      updatedAt: _parseTime(json['updated_at']),
    );
  }
}

/// 今日品种分化预告。
class SproutTodayForecast {
  const SproutTodayForecast({
    this.candidateVariety,
    this.qualifyingVarieties = const [],
    this.hintZh = '',
  });

  final SproutVariety? candidateVariety;
  final List<SproutVariety> qualifyingVarieties;
  final String hintZh;

  factory SproutTodayForecast.fromJson(Map<String, dynamic> json) {
    final rawList = (json['qualifying_varieties'] as List? ?? const []);
    final list = <SproutVariety>[];
    for (final item in rawList) {
      final v = SproutVariety.fromSlug('$item');
      if (v != null) list.add(v);
    }
    return SproutTodayForecast(
      candidateVariety:
          SproutVariety.fromSlug(json['candidate_variety'] as String?),
      qualifyingVarieties: list,
      hintZh: '${json['hint_zh'] ?? ''}',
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
  });

  final String day;
  final int score;
  final SproutStage stage;
  final SproutVariety? variety;
  final List<SproutVariety> traits;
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

  bool get isBloom => stage == SproutStage.bloom;
  bool get isHarvested => harvestedAt.isNotEmpty;

  String get displayName =>
      isBloom && variety != null ? variety!.labelZh : stage.labelZh;

  SproutDaySpecimen copyWith({
    String? note,
    String? harvestedAt,
  }) {
    return SproutDaySpecimen(
      day: day,
      score: score,
      stage: stage,
      variety: variety,
      traits: traits,
      realUsage: realUsage,
      eventCount: eventCount,
      sessionCount: sessionCount,
      cacheHitRate: cacheHitRate,
      reasoningTokens: reasoningTokens,
      machineCount: machineCount,
      agentCount: agentCount,
      topAgent: topAgent,
      topProject: topProject,
      isRecord: isRecord,
      note: note ?? this.note,
      harvestedAt: harvestedAt ?? this.harvestedAt,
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

  SproutGardenSnapshot withProfile(SproutProfile next) {
    return SproutGardenSnapshot(
      today: today,
      windowDays: windowDays,
      summary: summary,
      profile: next,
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
  }) {
    return SproutGardenSnapshot(
      today: today,
      windowDays: windowDays,
      summary: summary,
      profile: profile,
      todayForecast: todayForecast,
      days: [
        for (final d in days)
          d.day == day
              ? d.copyWith(note: note, harvestedAt: harvestedAt)
              : d,
      ],
      almanac: almanac,
      pots: pots,
      badges: badges,
    );
  }

  factory SproutGardenSnapshot.fromJson(Map<String, dynamic> json) {
    return SproutGardenSnapshot(
      today: '${json['today'] ?? ''}',
      windowDays: _asInt(json['window_days'], fallback: 90),
      summary: SproutGardenSummary.fromJson(
        (json['summary'] as Map<String, dynamic>?) ?? const {},
      ),
      profile: SproutProfile.fromJson(
        (json['profile'] as Map<String, dynamic>?) ?? const {},
      ),
      todayForecast: SproutTodayForecast.fromJson(
        (json['today_forecast'] as Map<String, dynamic>?) ?? const {},
      ),
      days: [
        for (final e in (json['days'] as List? ?? const []))
          if (e is Map<String, dynamic>) SproutDaySpecimen.fromJson(e),
      ],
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

/// 构造演示模式下的 90 天轻芽温室，便于未连后端时直接体验完整玩法。
SproutGardenSnapshot buildDemoSproutGarden([DateTime? nowOverride]) {
  final now = nowOverride ?? DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  String fmtDay(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  final sampleVarieties = <int, SproutVariety>{
    0: SproutVariety.twin,
    1: SproutVariety.frost,
    2: SproutVariety.moonlight,
    3: SproutVariety.sunny,
    4: SproutVariety.dew,
    5: SproutVariety.golden,
    6: SproutVariety.cloud,
    8: SproutVariety.sunny,
    9: SproutVariety.amber,
    11: SproutVariety.moonlight,
    13: SproutVariety.twin,
    16: SproutVariety.sunny,
    18: SproutVariety.frost,
    21: SproutVariety.dew,
    24: SproutVariety.sunny,
    28: SproutVariety.cloud,
  };

  final days = <SproutDaySpecimen>[];
  final counts = <SproutVariety, int>{};
  final firstDay = <SproutVariety, String>{};
  final lastDay = <SproutVariety, String>{};

  for (var offset = 89; offset >= 0; offset--) {
    final d = today.subtract(Duration(days: offset));
    final key = fmtDay(d);
    final v = sampleVarieties[offset];
    if (v != null) {
      final score = v == SproutVariety.golden ? 548 : 285 + (offset % 9) * 14;
      counts[v] = (counts[v] ?? 0) + 1;
      firstDay.putIfAbsent(v, () => key);
      lastDay[v] = key;
      days.add(
        SproutDaySpecimen(
          day: key,
          score: score,
          stage: SproutStage.bloom,
          variety: v,
          traits: v == SproutVariety.golden
              ? const [SproutVariety.twin, SproutVariety.frost]
              : const [],
          realUsage: score * 185000,
          eventCount: 48 + (offset % 40),
          sessionCount: 4 + (offset % 4),
          cacheHitRate: v == SproutVariety.frost ? 0.84 : 0.62,
          machineCount: v == SproutVariety.cloud ? 2 : 1,
          agentCount: v == SproutVariety.twin ? 2 : 1,
          topAgent: offset.isEven ? 'claude' : 'codex',
          topProject: offset % 3 == 0 ? 'agent-status' : 'couple-kitchen',
          isRecord: v == SproutVariety.golden,
          note: offset == 0
              ? '完成轻芽温室 2.0 玩法与双端同步联调'
              : (offset == 5 ? '破纪录高产冲刺，开出鎏金繁花！' : ''),
          harvestedAt: offset == 0 ? '' : '${key}T14:20:00Z',
        ),
      );
    } else if (offset % 4 == 1) {
      days.add(
        SproutDaySpecimen(
          day: key,
          score: 145,
          stage: SproutStage.flourish,
          realUsage: 21400000,
          eventCount: 34,
          sessionCount: 2,
          cacheHitRate: 0.58,
          machineCount: 1,
          agentCount: 1,
          topAgent: 'claude',
          topProject: 'agent-status',
        ),
      );
    } else if (offset % 3 == 2) {
      days.add(
        SproutDaySpecimen(
          day: key,
          score: 48,
          stage: SproutStage.sprout,
          realUsage: 6800000,
          eventCount: 14,
          sessionCount: 1,
          machineCount: 1,
          agentCount: 1,
          topAgent: 'codex',
          topProject: 'agent-status',
        ),
      );
    } else {
      days.add(SproutDaySpecimen(day: key, score: 0, stage: SproutStage.seed));
    }
  }

  final totalBlooms = sampleVarieties.length;
  final todayStr = fmtDay(today);
  return SproutGardenSnapshot(
    today: todayStr,
    windowDays: 90,
    summary: SproutGardenSummary(
      totalBlooms: totalBlooms,
      totalActiveDays: days.where((d) => d.score > 0).length,
      totalScore: days.fold<int>(0, (s, d) => s + d.score),
      currentStreak: 7,
      longestStreak: 9,
      bestDayScore: 548,
      bestDay: fmtDay(today.subtract(const Duration(days: 5))),
      treeLevel: 3,
      treeTitle: '温室主理人',
      nextLevelBlooms: 30,
    ),
    profile: const SproutProfile(
      equippedPot: SproutPot.celadon,
      featuredBadge: SproutBadgeKind.streak7,
    ),
    todayForecast: const SproutTodayForecast(
      candidateVariety: SproutVariety.twin,
      qualifyingVarieties: [SproutVariety.twin],
      hintZh: '今日已开出「双生连理芽」，再冲 235 分可进阶传说「鎏金繁花」',
    ),
    days: days,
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
    pots: [
      for (final p in SproutPot.values)
        SproutPotStatus(
          pot: p,
          requiredBlooms: p.requiredBlooms,
          unlocked: totalBlooms >= p.requiredBlooms,
          equipped: p == SproutPot.celadon,
        ),
    ],
    badges: [
      SproutBadgeStatus(
        badge: SproutBadgeKind.firstBloom,
        unlocked: true,
        progress: 1,
        target: 1,
        unlockedDay: fmtDay(today.subtract(const Duration(days: 28))),
      ),
      SproutBadgeStatus(
        badge: SproutBadgeKind.streak7,
        unlocked: true,
        progress: 7,
        target: 7,
        unlockedDay: todayStr,
        featured: true,
      ),
      SproutBadgeStatus(
        badge: SproutBadgeKind.garden30,
        unlocked: false,
        progress: totalBlooms,
        target: 30,
      ),
      SproutBadgeStatus(
        badge: SproutBadgeKind.forest100,
        unlocked: false,
        progress: totalBlooms,
        target: 100,
      ),
      SproutBadgeStatus(
        badge: SproutBadgeKind.cacheMaster,
        unlocked: true,
        progress: 1,
        target: 1,
        unlockedDay: fmtDay(today.subtract(const Duration(days: 18))),
      ),
      SproutBadgeStatus(
        badge: SproutBadgeKind.multiDevice,
        unlocked: true,
        progress: 1,
        target: 1,
        unlockedDay: fmtDay(today.subtract(const Duration(days: 28))),
      ),
      SproutBadgeStatus(
        badge: SproutBadgeKind.multiAgent,
        unlocked: true,
        progress: 1,
        target: 1,
        unlockedDay: fmtDay(today.subtract(const Duration(days: 13))),
      ),
      SproutBadgeStatus(
        badge: SproutBadgeKind.recordBreaker,
        unlocked: true,
        progress: 1,
        target: 1,
        unlockedDay: fmtDay(today.subtract(const Duration(days: 5))),
      ),
    ],
  );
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
