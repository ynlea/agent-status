import 'models.dart';

/// 轻芽灵动岛每日成长阶段（按当日任务产出自动进阶，次日零点自然开启新一株）。
enum SproutStage {
  /// 休眠种：今日尚无活跃产出
  seed,

  /// 破土芽：刚刚起步
  germinate,

  /// 初生嫩芽：稳定推进中（经典双叶）
  sprout,

  /// 抽枝展叶：高产推进中
  flourish,

  /// 繁芽初绽：今日高光时刻
  bloom;

  int get level => index + 1;

  String get slug => name;

  String get assetFileName => switch (this) {
        SproutStage.seed => 'stage_seed.png',
        SproutStage.germinate => 'stage_germinate.png',
        SproutStage.sprout => 'stage_sprout.png',
        SproutStage.flourish => 'stage_flourish.png',
        SproutStage.bloom => 'bloom_sunny.png',
      };

  String get labelZh => switch (this) {
        SproutStage.seed => '休眠种',
        SproutStage.germinate => '破土芽',
        SproutStage.sprout => '初生嫩芽',
        SproutStage.flourish => '抽枝展叶',
        SproutStage.bloom => '繁芽初绽',
      };

  String get shortTag => 'Lv.$level $labelZh';

  String get descriptionZh => switch (this) {
        SproutStage.seed => '今日尚未开工，静待第一轮会话唤醒',
        SproutStage.germinate => '嫩芽刚刚破土，今天的第一批任务已启程',
        SproutStage.sprout => '双叶舒展，编码节奏渐入佳境',
        SproutStage.flourish => '枝叶繁茂，今日多轮协作持续发力',
        SproutStage.bloom => '繁芽初绽，今天是高能输出的一天',
      };

  /// 进阶到下一阶段所需成长分（满级返回 null）。
  int? get nextThreshold => switch (this) {
        SproutStage.seed => 1,
        SproutStage.germinate => 25,
        SproutStage.sprout => 100,
        SproutStage.flourish => 260,
        SproutStage.bloom => null,
      };

  int get minScore => switch (this) {
        SproutStage.seed => 0,
        SproutStage.germinate => 1,
        SproutStage.sprout => 25,
        SproutStage.flourish => 100,
        SproutStage.bloom => 260,
      };

  static SproutStage fromScore(int score) {
    if (score >= 260) return SproutStage.bloom;
    if (score >= 100) return SproutStage.flourish;
    if (score >= 25) return SproutStage.sprout;
    if (score >= 1) return SproutStage.germinate;
    return SproutStage.seed;
  }

  static SproutStage fromSlug(String raw) {
    return switch (raw.trim().toLowerCase()) {
      'germinate' => SproutStage.germinate,
      'sprout' => SproutStage.sprout,
      'flourish' => SproutStage.flourish,
      'bloom' => SproutStage.bloom,
      _ => SproutStage.seed,
    };
  }
}

/// 品种稀有度分档。
enum SproutRarity {
  common,
  uncommon,
  rare,
  legendary;

  String get labelZh => switch (this) {
        SproutRarity.common => '常规',
        SproutRarity.uncommon => '进阶',
        SproutRarity.rare => '稀有',
        SproutRarity.legendary => '传说',
      };
}

/// 12 种满级开花品种（覆盖常规、进阶、稀有与双传说典藏）。
enum SproutVariety {
  sunny,
  dew,
  moonlight,
  sakura,
  twin,
  cloud,
  frost,
  amber,
  lotus,
  wisteria,
  golden,
  aurora;

  String get slug => name;

  String get assetFileName => 'bloom_$name.png';

  bool get isLegendary => rarity == SproutRarity.legendary;

  String get labelZh => switch (this) {
        SproutVariety.sunny => '晴日青芽',
        SproutVariety.dew => '晨露早芽',
        SproutVariety.moonlight => '月光夜芽',
        SproutVariety.sakura => '绯樱轻芽',
        SproutVariety.twin => '双生连理芽',
        SproutVariety.cloud => '云端双栖芽',
        SproutVariety.frost => '霜晶灵芽',
        SproutVariety.amber => '沉思琥珀芽',
        SproutVariety.lotus => '青莲静芽',
        SproutVariety.wisteria => '紫藤垂芽',
        SproutVariety.golden => '鎏金繁花',
        SproutVariety.aurora => '极光星兰',
      };

  SproutRarity get rarity => switch (this) {
        SproutVariety.sunny => SproutRarity.common,
        SproutVariety.dew => SproutRarity.uncommon,
        SproutVariety.moonlight => SproutRarity.uncommon,
        SproutVariety.sakura => SproutRarity.uncommon,
        SproutVariety.twin => SproutRarity.rare,
        SproutVariety.cloud => SproutRarity.rare,
        SproutVariety.frost => SproutRarity.rare,
        SproutVariety.amber => SproutRarity.rare,
        SproutVariety.lotus => SproutRarity.rare,
        SproutVariety.wisteria => SproutRarity.rare,
        SproutVariety.golden => SproutRarity.legendary,
        SproutVariety.aurora => SproutRarity.legendary,
      };

  String get conditionZh => switch (this) {
        SproutVariety.sunny => '每日满 260 分抽花可出 · 常规品种',
        SproutVariety.dew => '每日抽花可出 · 清晨活跃概率微升',
        SproutVariety.moonlight => '每日抽花可出 · 深夜专注概率微升',
        SproutVariety.sakura => '每日抽花可出 · 多轮顺滑完结概率微升',
        SproutVariety.twin => '每日抽花可出 · 多工具协作概率微升',
        SproutVariety.cloud => '每日抽花可出 · 多设备接力概率微升',
        SproutVariety.frost => '每日抽花可出 · 高缓存命中概率微升',
        SproutVariety.amber => '每日抽花可出 · 深度推理概率微升',
        SproutVariety.lotus => '每日抽花可出 · 单项目深耕概率微升',
        SproutVariety.wisteria => '每日抽花可出 · 连续活跃概率微升',
        SproutVariety.golden => '每日抽花传说掉落 · 10 抽典藏保底优先补齐未解锁传说',
        SproutVariety.aurora => '每日抽花传说掉落 · 10 抽典藏保底优先补齐未解锁传说',
      };

  String get poemZh => switch (this) {
        SproutVariety.sunny => '日光正好，三叶承露，稳稳托起今天的第一朵暖金星花。',
        SproutVariety.dew => '趁清晨人声未起，把第一缕清爽灵感凝成叶尖朝露。',
        SproutVariety.moonlight => '夜色越深，思绪越静，墨蓝叶脉在屏幕微光里悄悄开花。',
        SproutVariety.sakura => '顺滑收尾数轮对话，柔和绯樱舒展枝头，一瓣微光随风轻落。',
        SproutVariety.twin => '两种工具默契接力，在同一个项目里抽出并蒂双枝。',
        SproutVariety.cloud => '跨越桌面的多台设备遥相呼应，托起轻盈的云端连脉。',
        SproutVariety.frost => '高缓存命中像一层澄澈霜晶，让每一轮对话都省力顺滑。',
        SproutVariety.amber => '长时间沉浸推演，把复杂问题沉淀成温润发光的琥珀星核。',
        SproutVariety.lotus => '心无旁骛深耕一处，素白清莲托起圆润水珠，静静绽放。',
        SproutVariety.wisteria => '连日不断档的节奏，像淡紫藤穗垂落窗前，步步生香。',
        SproutVariety.golden => '破纪录的高能一日，重瓣暖金冠花为你的全力冲刺加冕。',
        SproutVariety.aurora => '极光凝作蝶兰双翼，幻彩蓝紫与珠光金脉在玻璃窗下静静流转。',
      };

  static SproutVariety? fromSlug(String? raw) {
    final key = (raw ?? '').trim().toLowerCase();
    for (final v in SproutVariety.values) {
      if (v.name == key) return v;
    }
    return null;
  }
}

/// 8 款由长期开花数逐步解锁的雅致花盆外观（均配三层真栽种前盆沿遮挡层）。
enum SproutPot {
  terracotta,
  wicker,
  obsidian,
  porcelain,
  celadon,
  glass,
  astral,
  mossStone;

  String get slug => this == SproutPot.mossStone ? 'moss_stone' : name;

  String get assetFileName => 'pot_$slug.png';

  String get frontAssetFileName => 'pot_${slug}_front.png';

  String get labelZh => switch (this) {
        SproutPot.terracotta => '素陶小盆',
        SproutPot.wicker => '藤编花篮',
        SproutPot.obsidian => '黑曜石钵',
        SproutPot.porcelain => '月白瓷盏',
        SproutPot.celadon => '青瓷茶盏',
        SproutPot.glass => '澄明琉璃',
        SproutPot.astral => '星穹浮台',
        SproutPot.mossStone => '苔石微景',
      };

  String get descriptionZh => switch (this) {
        SproutPot.terracotta => '手拉暖陶刻槽小盆配浅碟，陪你种下第一颗种子',
        SproutPot.wicker => '阳光晒暖的手编蜜色藤篮，衬着柔软亚麻内衬与田园气息',
        SproutPot.obsidian => '釉光切面黑曜石钵缀以鎏金翡翠细纹，深沉利落',
        SproutPot.porcelain => '温润月白高足瓷盏配淡墨青花枝，清雅含蓄如书案小景',
        SproutPot.celadon => '宋式莲瓣影青高足瓷盏，冰裂玉釉映衬舒展花枝',
        SproutPot.glass => '手工吹制淡碧水晶玻璃钵配细铜沿，能看清花茎探入底土',
        SproutPot.astral => '星蓝珐琅圣杯配古金星轨环，资深园丁典藏花器',
        SproutPot.mossStone => '山溪青石细凿成钵，盆沿覆着绒润山苔与圆石，静谧生趣',
      };

  int get requiredBlooms => switch (this) {
        SproutPot.terracotta => 0,
        SproutPot.wicker => 2,
        SproutPot.obsidian => 5,
        SproutPot.porcelain => 10,
        SproutPot.celadon => 15,
        SproutPot.glass => 22,
        SproutPot.astral => 30,
        SproutPot.mossStone => 45,
      };

  static SproutPot fromSlug(String? raw) {
    final key = (raw ?? '').trim().toLowerCase();
    for (final p in SproutPot.values) {
      if (p.slug == key || p.name.toLowerCase() == key) return p;
    }
    return SproutPot.terracotta;
  }
}

/// 8 枚长期里程碑徽章。
enum SproutBadgeKind {
  firstBloom('first_bloom', 'badge_first_bloom.png', '初次破土', '首次收获 1 株满级开花标本'),
  streak7('streak_7', 'badge_streak_7.png', '七日花期', '连续 7 天保持活跃开发节奏'),
  garden30('garden_30', 'badge_garden_30.png', '繁花满园', '温室累计收获 30 株开花标本'),
  forest100('forest_100', 'badge_forest_100.png', '常青之森', '温室累计收获 100 株开花标本'),
  cacheMaster('cache_master', 'badge_cache_master.png', '缓存大师', '单日达成高缓存命中高效协作'),
  multiDevice('multi_device', 'badge_multi_device.png', '多端交响', '单日多台设备接力完成开发'),
  multiAgent('multi_agent', 'badge_multi_agent.png', '百工齐鸣', '单日协同使用 2 种以上工具'),
  recordBreaker('record_breaker', 'badge_record_breaker.png', '破界超频', '开出传说典藏花卉刷新高光日');

  const SproutBadgeKind(
    this.slug,
    this.assetFileName,
    this.labelZh,
    this.conditionZh,
  );

  final String slug;
  final String assetFileName;
  final String labelZh;
  final String conditionZh;

  static SproutBadgeKind? fromSlug(String? raw) {
    final key = (raw ?? '').trim().toLowerCase();
    for (final b in SproutBadgeKind.values) {
      if (b.slug == key) return b;
    }
    return null;
  }
}

/// 轻芽实时情绪状态（与多设备会话优先级完全一致）。
enum SproutMood {
  /// 服务未连接
  offline,

  /// 无活跃会话，静置待命
  idle,

  /// 有任务运行中，轻柔舒展发光
  working,

  /// 有会话等待人工确认，轻晃并变色提醒
  confirm,

  /// 有刚完成的会话，清新亮起
  done;

  String get labelZh => switch (this) {
        SproutMood.offline => '离线休眠',
        SproutMood.idle => '静置待命',
        SproutMood.working => '生长吸收中',
        SproutMood.confirm => '待你确认',
        SproutMood.done => '刚完成一轮',
      };

  bool get shouldAnimate =>
      this == SproutMood.working || this == SproutMood.confirm;
}

/// 灵动岛与总览嫩芽当前综合快照（成长阶段 + 满级品种 + 已装备花盆 + 实时情绪 + 下一级进度）。
class SproutGrowthState {
  const SproutGrowthState({
    required this.stage,
    required this.mood,
    required this.score,
    required this.stageProgress,
    required this.todayTokens,
    required this.todayEvents,
    this.variety,
    this.equippedPot = SproutPot.terracotta,
  });

  final SproutStage stage;
  final SproutMood mood;

  /// 今日综合成长分（由当日 Token 消耗、调用轮次与活跃/完成会话加权计算）。
  final int score;

  /// 当前阶段朝下一阶段的进度（0.0..1.0；满级固定为 1.0）。
  final double stageProgress;

  final int todayTokens;
  final int todayEvents;

  /// 达到满级后结出的当日品种（未满级或未同步温室数据时为 null，渲染默认晴日青芽）。
  final SproutVariety? variety;

  /// 用户当前装备的花盆外观（双端同步）。
  final SproutPot equippedPot;

  bool get isMaxStage => stage == SproutStage.bloom;

  /// 当日展示名称：满级且已知具体品种时展示品种名，否则展示阶段名。
  String get displayTitle {
    if (isMaxStage && variety != null) {
      return variety!.labelZh;
    }
    return stage.labelZh;
  }

  /// 对应的手绘植物素材文件名。
  String get plantAssetFileName {
    if (isMaxStage && variety != null) {
      return variety!.assetFileName;
    }
    return stage.assetFileName;
  }

  /// 下一阶段提示文案（用于悬停提示与展开面板副标）。
  String get hintText {
    if (mood == SproutMood.offline) return '连接服务后自动记录今日成长';
    if (mood == SproutMood.confirm) return '有会话等待人工确认，点击查看详情';
    if (isMaxStage) {
      if (variety != null) {
        return '${variety!.labelZh} · 今日已收入温室';
      }
      return '${stage.labelZh} · 今日已达满级';
    }
    final next = SproutStage.values[stage.index + 1];
    final pct = (stageProgress * 100).round().clamp(0, 99);
    return '${stage.labelZh} · 距「${next.labelZh}」$pct%';
  }

  SproutGrowthState copyWith({
    SproutStage? stage,
    SproutMood? mood,
    int? score,
    double? stageProgress,
    int? todayTokens,
    int? todayEvents,
    SproutVariety? variety,
    bool clearVariety = false,
    SproutPot? equippedPot,
  }) {
    return SproutGrowthState(
      stage: stage ?? this.stage,
      mood: mood ?? this.mood,
      score: score ?? this.score,
      stageProgress: stageProgress ?? this.stageProgress,
      todayTokens: todayTokens ?? this.todayTokens,
      todayEvents: todayEvents ?? this.todayEvents,
      variety: clearVariety ? null : (variety ?? this.variety),
      equippedPot: equippedPot ?? this.equippedPot,
    );
  }

  /// 根据连接状态、当前会话与今日用量推导嫩芽生长快照。
  factory SproutGrowthState.compute({
    required bool connected,
    required int confirmCount,
    required int workingCount,
    required int doneCount,
    int? todayTokens,
    int todayEvents = 0,
    SproutVariety? variety,
    SproutPot equippedPot = SproutPot.terracotta,
  }) {
    final mood = !connected
        ? SproutMood.offline
        : confirmCount > 0
            ? SproutMood.confirm
            : workingCount > 0
                ? SproutMood.working
                : doneCount > 0
                    ? SproutMood.done
                    : SproutMood.idle;

    final safeTokens = (todayTokens ?? 0) < 0 ? 0 : (todayTokens ?? 0);
    final safeEvents = todayEvents < 0 ? 0 : todayEvents;
    final activeBoost =
        (workingCount > 0 || confirmCount > 0 || doneCount > 0) ? 1 : 0;

    // 成长分规则（每日自然开启新株，历史成果归档进轻芽温室）：
    // - 每 200k 真实用量记 1 分（52M 即可单独达满级）
    // - 每次有效调用记 1 分（260 次调用亦可满级）
    // - 当日每个已完成根会话额外 +8 分，只要开始工作至少 1 分（破土）
    final tokenPoints = safeTokens ~/ 200000;
    final donePoints = doneCount * 8;
    final rawScore = tokenPoints + safeEvents + donePoints;
    final score =
        rawScore > 0 ? rawScore : ((safeTokens > 0 || activeBoost > 0) ? 1 : 0);

    final stage = SproutStage.fromScore(score);
    final next = stage.nextThreshold;
    final double progress;
    if (next == null) {
      progress = 1.0;
    } else {
      final span = (next - stage.minScore).clamp(1, 1000000);
      progress = ((score - stage.minScore) / span).clamp(0.0, 1.0);
    }

    return SproutGrowthState(
      stage: stage,
      mood: mood,
      score: score,
      stageProgress: progress,
      todayTokens: safeTokens,
      todayEvents: safeEvents,
      variety: stage == SproutStage.bloom ? variety : null,
      equippedPot: equippedPot,
    );
  }

  /// 为预览页按目标阶段与会话状态构造演示快照。
  factory SproutGrowthState.preview({
    required SproutStage stage,
    required SessionState sessionState,
    bool connected = true,
    SproutVariety? variety,
    SproutPot equippedPot = SproutPot.terracotta,
  }) {
    final mood = !connected
        ? SproutMood.offline
        : switch (sessionState) {
            SessionState.confirm => SproutMood.confirm,
            SessionState.working => SproutMood.working,
            SessionState.done => SproutMood.done,
            SessionState.idle => SproutMood.idle,
          };
    final previewScore = switch (stage) {
      SproutStage.seed => 0,
      SproutStage.germinate => 12,
      SproutStage.sprout => 62,
      SproutStage.flourish => 180,
      SproutStage.bloom => 320,
    };
    final next = stage.nextThreshold;
    final progress = next == null
        ? 1.0
        : ((previewScore - stage.minScore) / (next - stage.minScore))
            .clamp(0.0, 1.0);
    final tokens = switch (stage) {
      SproutStage.seed => 0,
      SproutStage.germinate => 1800000,
      SproutStage.sprout => 11200000,
      SproutStage.flourish => 34500000,
      SproutStage.bloom => 68400000,
    };
    final events = switch (stage) {
      SproutStage.seed => 0,
      SproutStage.germinate => 6,
      SproutStage.sprout => 32,
      SproutStage.flourish => 96,
      SproutStage.bloom => 188,
    };
    return SproutGrowthState(
      stage: stage,
      mood: mood,
      score: previewScore,
      stageProgress: progress,
      todayTokens: tokens,
      todayEvents: events,
      variety: stage == SproutStage.bloom
          ? (variety ?? SproutVariety.sunny)
          : null,
      equippedPot: equippedPot,
    );
  }
}

/// 根据实时情绪、成长阶段与当日品种，生成轻触盆栽时的简短心声短语。
String sproutWhisperText(
  SproutGrowthState growth, {
  int tapIndex = 0,
  double? cacheHitRate,
  int streak = 0,
}) {
  if (growth.mood == SproutMood.offline) {
    return '等重新连上服务，我就继续帮你记下今天的成长。';
  }
  if (growth.mood == SproutMood.confirm) {
    return '晃晃叶子提醒你，有会话正等着你点一下确认呢。';
  }
  final pool = <String>[
    if (growth.isMaxStage && growth.variety != null) growth.variety!.poemZh,
    if (growth.mood == SproutMood.working) '正在吸收这轮协作的养分，叶片舒展得很轻快。',
    if (growth.mood == SproutMood.done) '刚刚顺利收尾一轮任务，今天又向前迈了一步。',
    if (cacheHitRate != null && cacheHitRate >= 0.7)
      '今天缓存命中率 ${(cacheHitRate * 100).round()}%，省下了不少力气。',
    if (streak >= 3) '已经连续活跃 $streak 天了，温室里的绿意越来越茂盛。',
    if (!growth.isMaxStage && growth.score > 0)
      '距离今天绽放还差 ${260 - growth.score} 分，慢慢推进就好。',
    '点进轻芽温室，可以翻看过去开出的每一株标本。',
  ];
  if (pool.isEmpty) {
    return growth.stage.descriptionZh;
  }
  return pool[tapIndex.abs() % pool.length];
}
