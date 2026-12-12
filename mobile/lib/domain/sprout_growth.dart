import 'models.dart';

/// 单自然日最多可抽取花朵次数。
const int kSproutMaxDailyDraws = 3;

/// 单日解锁第 1 / 2 / 3 次抽花对应的成长分阈值（150 / 500 / 1200）。
const List<int> kSproutDrawThresholds = [150, 500, 1200];

/// 按当日成长分计算已解锁的抽花次数（0..3）。
int sproutUnlockedDrawsFromScore(int score) {
  var unlocked = 0;
  for (final th in kSproutDrawThresholds) {
    if (score >= th) unlocked++;
  }
  return unlocked;
}

/// 返回第 1 / 2 / 3 次抽花对应的门槛分。
int sproutThresholdForSlot(int slot) {
  if (slot <= 1) return kSproutDrawThresholds.first;
  if (slot >= kSproutDrawThresholds.length) return kSproutDrawThresholds.last;
  return kSproutDrawThresholds[slot - 1];
}

/// 返回尚未解锁的下一档抽花门槛分（已满 3 抽返回 0）。
int sproutNextDrawThreshold(int score) {
  for (final th in kSproutDrawThresholds) {
    if (score < th) return th;
  }
  return 0;
}

/// 返回第 1 / 2 / 3 次抽花对应的稀有与传说权重倍率（1.0x / 1.2x / 1.5x）。
double sproutDrawBonusMultiplier(int slot) {
  if (slot >= 3) return 1.5;
  if (slot == 2) return 1.2;
  return 1.0;
}

/// 按等效产出加权计算单日成长分（与后端 computeSproutScore 完全一致）：
/// - 输出与推理每满 10,000 +1 分
/// - 新输入与缓存写入每满 200,000 +1 分
/// - 缓存命中每满 5,000,000 +1 分（大幅降权）
/// - 每 2 次调用 +1 分，每个主会话 +8 分；有任意活跃保底 1 分
int computeSproutWeightedScore({
  UsageMetrics? metrics,
  int? fallbackTotalTokens,
  int fallbackEvents = 0,
  int sessionCount = 0,
  bool hasActiveActivity = false,
}) {
  final safeSessions = sessionCount < 0 ? 0 : sessionCount;
  if (metrics != null) {
    final inTok = metrics.inputTokens < 0 ? 0 : metrics.inputTokens;
    final outTok = metrics.outputTokens < 0 ? 0 : metrics.outputTokens;
    final reasonTok = metrics.reasoningTokens < 0 ? 0 : metrics.reasoningTokens;
    final cwTok = metrics.cacheWriteTokens < 0 ? 0 : metrics.cacheWriteTokens;
    final chTok = metrics.cacheHitTokens < 0 ? 0 : metrics.cacheHitTokens;
    final events = metrics.eventCount > fallbackEvents
        ? metrics.eventCount
        : (fallbackEvents < 0 ? 0 : fallbackEvents);
    final raw = (outTok + reasonTok) ~/ 10000 +
        (inTok + cwTok) ~/ 200000 +
        chTok ~/ 5000000 +
        events ~/ 2 +
        safeSessions * 8;
    if (raw > 0) return raw;
    if (inTok > 0 ||
        outTok > 0 ||
        reasonTok > 0 ||
        cwTok > 0 ||
        chTok > 0 ||
        events > 0 ||
        safeSessions > 0 ||
        hasActiveActivity) {
      return 1;
    }
    return 0;
  }

  final safeTokens = (fallbackTotalTokens ?? 0) < 0 ? 0 : (fallbackTotalTokens ?? 0);
  final safeEvents = fallbackEvents < 0 ? 0 : fallbackEvents;
  // 缺少拆分明细时（如仅拿到总用量估算）按温和折算系数估算等效产出。
  final raw = safeTokens ~/ 400000 + safeEvents ~/ 2 + safeSessions * 8;
  if (raw > 0) return raw;
  if (safeTokens > 0 || safeEvents > 0 || safeSessions > 0 || hasActiveActivity) {
    return 1;
  }
  return 0;
}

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
        SproutStage.sprout => 75,
        SproutStage.flourish => 150,
        SproutStage.bloom => null,
      };

  int get minScore => switch (this) {
        SproutStage.seed => 0,
        SproutStage.germinate => 1,
        SproutStage.sprout => 25,
        SproutStage.flourish => 75,
        SproutStage.bloom => 150,
      };

  static SproutStage fromScore(int score) {
    if (score >= 150) return SproutStage.bloom;
    if (score >= 75) return SproutStage.flourish;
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

/// 轻芽温室主题分组（支持后续持续扩展主题花系列）。
enum SproutTheme {
  classic('classic', '轻芽经典'),
  cnTraditional('cn_traditional', '中国传统花');

  const SproutTheme(this.slug, this.labelZh);
  final String slug;
  final String labelZh;

  static SproutTheme fromSlug(String? raw) {
    return switch ((raw ?? '').trim().toLowerCase()) {
      'cn_traditional' => SproutTheme.cnTraditional,
      _ => SproutTheme.classic,
    };
  }
}

/// 每日抽花主题池选择（双端同步）。
enum SproutDrawPool {
  all('all', '全部主题', '全部'),
  classic('classic', '轻芽经典', '经典'),
  cnTraditional('cn_traditional', '中国传统花', '传统花');

  const SproutDrawPool(this.slug, this.labelZh, this.shortLabelZh);
  final String slug;
  final String labelZh;
  final String shortLabelZh;

  bool containsTheme(SproutTheme theme) => switch (this) {
        SproutDrawPool.all => true,
        SproutDrawPool.classic => theme == SproutTheme.classic,
        SproutDrawPool.cnTraditional => theme == SproutTheme.cnTraditional,
      };

  bool containsVariety(SproutVariety variety) => containsTheme(variety.theme);

  static SproutDrawPool fromSlug(String? raw) {
    return switch ((raw ?? '').trim().toLowerCase()) {
      'classic' => SproutDrawPool.classic,
      'cn_traditional' => SproutDrawPool.cnTraditional,
      _ => SproutDrawPool.all,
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

/// 32 种满级开花品种（轻芽经典 12 种 + 中国传统花 20 种）。
enum SproutVariety {
  // ── 轻芽经典（12 种）──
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
  aurora,

  // ── 中国传统花（20 种）──
  cnYingchun,
  cnPeach,
  cnGardenia,
  cnChinarose,
  cnApricot,
  cnBegonia,
  cnAzalea,
  cnPomegranate,
  cnOsmanthus,
  cnNarcissus,
  cnOrchid,
  cnChrysanthemum,
  cnRedLotus,
  cnCamellia,
  cnMagnolia,
  cnHibiscus,
  cnWintersweet,
  cnPlum,
  cnPeony,
  cnQionghua;

  String get slug => switch (this) {
        SproutVariety.cnYingchun => 'cn_yingchun',
        SproutVariety.cnPeach => 'cn_peach',
        SproutVariety.cnGardenia => 'cn_gardenia',
        SproutVariety.cnChinarose => 'cn_chinarose',
        SproutVariety.cnApricot => 'cn_apricot',
        SproutVariety.cnBegonia => 'cn_begonia',
        SproutVariety.cnAzalea => 'cn_azalea',
        SproutVariety.cnPomegranate => 'cn_pomegranate',
        SproutVariety.cnOsmanthus => 'cn_osmanthus',
        SproutVariety.cnNarcissus => 'cn_narcissus',
        SproutVariety.cnOrchid => 'cn_orchid',
        SproutVariety.cnChrysanthemum => 'cn_chrysanthemum',
        SproutVariety.cnRedLotus => 'cn_red_lotus',
        SproutVariety.cnCamellia => 'cn_camellia',
        SproutVariety.cnMagnolia => 'cn_magnolia',
        SproutVariety.cnHibiscus => 'cn_hibiscus',
        SproutVariety.cnWintersweet => 'cn_wintersweet',
        SproutVariety.cnPlum => 'cn_plum',
        SproutVariety.cnPeony => 'cn_peony',
        SproutVariety.cnQionghua => 'cn_qionghua',
        _ => name,
      };

  SproutTheme get theme => switch (this) {
        SproutVariety.sunny ||
        SproutVariety.dew ||
        SproutVariety.moonlight ||
        SproutVariety.sakura ||
        SproutVariety.twin ||
        SproutVariety.cloud ||
        SproutVariety.frost ||
        SproutVariety.amber ||
        SproutVariety.lotus ||
        SproutVariety.wisteria ||
        SproutVariety.golden ||
        SproutVariety.aurora =>
          SproutTheme.classic,
        _ => SproutTheme.cnTraditional,
      };

  String get assetFileName => 'bloom_$slug.png';

  bool get isLegendary => rarity == SproutRarity.legendary;

  /// 对应的习惯亲和键（与后端 qualifyDayAffinity 输出的 9 项特征键一一对齐）。
  String? get affinityTraitKey => switch (this) {
        SproutVariety.dew ||
        SproutVariety.cnApricot ||
        SproutVariety.cnMagnolia =>
          'dew',
        SproutVariety.moonlight || SproutVariety.cnWintersweet => 'moonlight',
        SproutVariety.sakura || SproutVariety.cnAzalea => 'sakura',
        SproutVariety.twin || SproutVariety.cnPomegranate => 'twin',
        SproutVariety.cloud || SproutVariety.cnHibiscus => 'cloud',
        SproutVariety.frost ||
        SproutVariety.cnNarcissus ||
        SproutVariety.cnCamellia =>
          'frost',
        SproutVariety.amber || SproutVariety.cnChrysanthemum => 'amber',
        SproutVariety.lotus ||
        SproutVariety.cnOrchid ||
        SproutVariety.cnRedLotus =>
          'lotus',
        SproutVariety.wisteria ||
        SproutVariety.cnBegonia ||
        SproutVariety.cnOsmanthus =>
          'wisteria',
        _ => null,
      };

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
        SproutVariety.cnYingchun => '金腰迎春',
        SproutVariety.cnPeach => '灼灼桃花',
        SproutVariety.cnGardenia => '清夏栀子',
        SproutVariety.cnChinarose => '四季月季',
        SproutVariety.cnApricot => '春晓杏花',
        SproutVariety.cnBegonia => '西府海棠',
        SproutVariety.cnAzalea => '映山杜鹃',
        SproutVariety.cnPomegranate => '绛火石榴',
        SproutVariety.cnOsmanthus => '十里丹桂',
        SproutVariety.cnNarcissus => '凌波水仙',
        SproutVariety.cnOrchid => '空谷春兰',
        SproutVariety.cnChrysanthemum => '东篱秋菊',
        SproutVariety.cnRedLotus => '映日芙蕖',
        SproutVariety.cnCamellia => '醉雪山茶',
        SproutVariety.cnMagnolia => '望春玉兰',
        SproutVariety.cnHibiscus => '三醉芙蓉',
        SproutVariety.cnWintersweet => '踏雪蜡梅',
        SproutVariety.cnPlum => '暗香朱梅',
        SproutVariety.cnPeony => '国色牡丹',
        SproutVariety.cnQionghua => '广陵琼花',
      };

  SproutRarity get rarity => switch (this) {
        SproutVariety.sunny ||
        SproutVariety.cnYingchun ||
        SproutVariety.cnPeach ||
        SproutVariety.cnGardenia ||
        SproutVariety.cnChinarose =>
          SproutRarity.common,
        SproutVariety.dew ||
        SproutVariety.moonlight ||
        SproutVariety.sakura ||
        SproutVariety.cnApricot ||
        SproutVariety.cnBegonia ||
        SproutVariety.cnAzalea ||
        SproutVariety.cnPomegranate ||
        SproutVariety.cnOsmanthus ||
        SproutVariety.cnNarcissus =>
          SproutRarity.uncommon,
        SproutVariety.twin ||
        SproutVariety.cloud ||
        SproutVariety.frost ||
        SproutVariety.amber ||
        SproutVariety.lotus ||
        SproutVariety.wisteria ||
        SproutVariety.cnOrchid ||
        SproutVariety.cnChrysanthemum ||
        SproutVariety.cnRedLotus ||
        SproutVariety.cnCamellia ||
        SproutVariety.cnMagnolia ||
        SproutVariety.cnHibiscus ||
        SproutVariety.cnWintersweet =>
          SproutRarity.rare,
        SproutVariety.golden ||
        SproutVariety.aurora ||
        SproutVariety.cnPlum ||
        SproutVariety.cnPeony ||
        SproutVariety.cnQionghua =>
          SproutRarity.legendary,
      };

  String get shortCueZh => switch (this) {
        SproutVariety.sunny ||
        SproutVariety.cnYingchun ||
        SproutVariety.cnPeach ||
        SproutVariety.cnGardenia ||
        SproutVariety.cnChinarose =>
          '满 150 分抽花可出',
        SproutVariety.dew ||
        SproutVariety.cnApricot ||
        SproutVariety.cnMagnolia =>
          '清晨活跃概率微升',
        SproutVariety.moonlight || SproutVariety.cnWintersweet => '深夜专注概率微升',
        SproutVariety.sakura || SproutVariety.cnAzalea => '多轮完结概率微升',
        SproutVariety.twin || SproutVariety.cnPomegranate => '多工具协同概率微升',
        SproutVariety.cloud || SproutVariety.cnHibiscus => '多设备接力概率微升',
        SproutVariety.frost ||
        SproutVariety.cnNarcissus ||
        SproutVariety.cnCamellia =>
          '高缓存命中概率微升',
        SproutVariety.amber || SproutVariety.cnChrysanthemum => '深度推理概率微升',
        SproutVariety.lotus ||
        SproutVariety.cnOrchid ||
        SproutVariety.cnRedLotus =>
          '单项目深耕概率微升',
        SproutVariety.wisteria ||
        SproutVariety.cnBegonia ||
        SproutVariety.cnOsmanthus =>
          '连续活跃概率微升',
        SproutVariety.golden ||
        SproutVariety.aurora ||
        SproutVariety.cnPlum ||
        SproutVariety.cnPeony ||
        SproutVariety.cnQionghua =>
          '传说 · 15 抽保底补齐',
      };

  String get conditionZh => switch (this) {
        SproutVariety.sunny => '每日满 150 分抽花可出 · 常规品种',
        SproutVariety.cnYingchun ||
        SproutVariety.cnPeach ||
        SproutVariety.cnGardenia ||
        SproutVariety.cnChinarose =>
          '中国传统花池 / 全池抽花可出 · 常规品种',
        SproutVariety.dew => '每日抽花可出 · 清晨活跃概率微升',
        SproutVariety.moonlight => '每日抽花可出 · 深夜专注概率微升',
        SproutVariety.sakura => '每日抽花可出 · 多轮顺滑完结概率微升',
        SproutVariety.twin => '每日抽花可出 · 多工具协作概率微升',
        SproutVariety.cloud => '每日抽花可出 · 多设备接力概率微升',
        SproutVariety.frost => '每日抽花可出 · 高缓存命中概率微升',
        SproutVariety.amber => '每日抽花可出 · 深度推理概率微升',
        SproutVariety.lotus => '每日抽花可出 · 单项目深耕概率微升',
        SproutVariety.wisteria => '每日抽花可出 · 连续活跃概率微升',
        SproutVariety.cnApricot || SproutVariety.cnMagnolia =>
          '中国传统花池 / 全池可出 · 清晨活跃概率微升',
        SproutVariety.cnWintersweet => '中国传统花池 / 全池可出 · 深夜专注概率微升',
        SproutVariety.cnAzalea => '中国传统花池 / 全池可出 · 多轮顺滑完结概率微升',
        SproutVariety.cnPomegranate => '中国传统花池 / 全池可出 · 多工具协作概率微升',
        SproutVariety.cnHibiscus => '中国传统花池 / 全池可出 · 多设备接力概率微升',
        SproutVariety.cnNarcissus || SproutVariety.cnCamellia =>
          '中国传统花池 / 全池可出 · 高缓存命中概率微升',
        SproutVariety.cnChrysanthemum => '中国传统花池 / 全池可出 · 深度推理概率微升',
        SproutVariety.cnOrchid || SproutVariety.cnRedLotus =>
          '中国传统花池 / 全池可出 · 单项目深耕概率微升',
        SproutVariety.cnBegonia || SproutVariety.cnOsmanthus =>
          '中国传统花池 / 全池可出 · 连续活跃概率微升',
        SproutVariety.golden || SproutVariety.aurora =>
          '每日抽花传说掉落 · 15 抽典藏保底优先补齐未解锁传说',
        SproutVariety.cnPlum ||
        SproutVariety.cnPeony ||
        SproutVariety.cnQionghua =>
          '中国传统花传说掉落 · 15 抽典藏保底优先补齐未解锁传说',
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
        SproutVariety.cnYingchun => '像一天里最先亮起的轻快节奏，金腰迎春趁清早微凉拉开新篇章。',
        SproutVariety.cnPeach => '思路顺滑铺开，灼灼桃花在春风里一朵接一朵亮起。',
        SproutVariety.cnGardenia => '把浮躁滤净，只留下象牙栀子般清透利落的一段实现。',
        SproutVariety.cnChinarose => '不挑晴雨的稳健产出，月季重瓣日复一日开出四时不歇的好状态。',
        SproutVariety.cnApricot => '晨间破开第一道卡点，红萼白瓣如春风拂过杏园般轻盈登榜。',
        SproutVariety.cnBegonia => '几处零星想法串珠成穗，西府海棠经反复打磨渐成明霞。',
        SproutVariety.cnAzalea => '多轮对话集中推进，映山杜鹃把漫山灵感燃成一片明亮春色。',
        SproutVariety.cnPomegranate => '高能时段火力全开，绛火石榴把蓄力已久的改动收成饱满硕果。',
        SproutVariety.cnOsmanthus => '不张扬却满室留香，十里丹桂稳稳折下阶段里的关键一枝。',
        SproutVariety.cnNarcissus => '上下文清澈省力，金盏银台把复杂协作走出凌波般的轻盈感。',
        SproutVariety.cnOrchid => '静守一处核心难题深耕到底，空谷春兰无人催促也自有清芳。',
        SproutVariety.cnChrysanthemum => '漫长推演中沉住气息，东篱秋菊在尾声立起从容不迫的晚节金辉。',
        SproutVariety.cnRedLotus => '在庞杂上下文里守住清晰边界，映日芙蕖一枝独秀却洁净通透。',
        SproutVariety.cnCamellia => '长周期推进稳扎稳打，醉雪山茶越到攻坚时刻越显端庄定力。',
        SproutVariety.cnMagnolia => '在新里程碑伊始率先破题，望春玉兰落笔如白玉盏承接晨光。',
        SproutVariety.cnHibiscus => '从早到晚随想法层层润色，三醉芙蓉越改越见温润神采。',
        SproutVariety.cnWintersweet => '深夜静谧攻坚时独放微光，踏雪蜡梅把冷门难关熬出透亮回甘。',
        SproutVariety.cnPlum => '直面最硬的难关率先破局，暗香朱梅于凛冬深处独开一枝天下春。',
        SproutVariety.cnPeony => '集大成的高能一日，国色牡丹把万千细节汇聚成总领群芳的盛放时刻。',
        SproutVariety.cnQionghua => '可遇不可求的灵感奇遇，广陵琼花八瓣拱珠成章，四海独此一株。',
      };

  static SproutVariety? fromSlug(String? raw) {
    final key = (raw ?? '').trim().toLowerCase();
    for (final v in SproutVariety.values) {
      if (v.slug == key || v.name.toLowerCase() == key) return v;
    }
    return null;
  }
}

/// 13 款雅致花盆外观（轻芽经典 8 款按累计开花数解锁 + 中国传统花 5 款按本主题图鉴收录数解锁）。
enum SproutPot {
  terracotta,
  wicker,
  obsidian,
  porcelain,
  celadon,
  glass,
  astral,
  mossStone,
  cnZisha,
  cnGeyao,
  cnJunyao,
  cnTihong,
  cnCloisonne;

  String get slug => switch (this) {
        SproutPot.mossStone => 'moss_stone',
        SproutPot.cnZisha => 'cn_zisha',
        SproutPot.cnGeyao => 'cn_geyao',
        SproutPot.cnJunyao => 'cn_junyao',
        SproutPot.cnTihong => 'cn_tihong',
        SproutPot.cnCloisonne => 'cn_cloisonne',
        _ => name,
      };

  SproutTheme get theme => switch (this) {
        SproutPot.cnZisha ||
        SproutPot.cnGeyao ||
        SproutPot.cnJunyao ||
        SproutPot.cnTihong ||
        SproutPot.cnCloisonne =>
          SproutTheme.cnTraditional,
        _ => SproutTheme.classic,
      };

  bool get isThemeVarietyUnlock => theme == SproutTheme.cnTraditional;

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
        SproutPot.cnZisha => '宜兴紫砂盆',
        SproutPot.cnGeyao => '哥窑海棠盆',
        SproutPot.cnJunyao => '钧窑玫瑰紫盆',
        SproutPot.cnTihong => '剔红雕漆盆',
        SproutPot.cnCloisonne => '景泰蓝珐琅盆',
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
        SproutPot.cnZisha => '清式宜兴四方紫砂盆，栗褐砂泥素朴透气，壁绘清雅兰竹',
        SproutPot.cnGeyao => '宋代哥窑四瓣海棠式花盆，如意云头足配金丝铁线双色开片',
        SproutPot.cnJunyao => '北宋官钧菱花式花盆，天蓝乳光自然窑变为霞彩玫瑰紫红',
        SproutPot.cnTihong => '明清剔红朱砂雕漆六方盆，满雕缠枝回纹配暗金铜边',
        SproutPot.cnCloisonne => '清宫铜胎掐丝珐琅莲口大盆，宝石蓝地鎏金宝相花典藏华器',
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
        SproutPot.cnZisha => 2,
        SproutPot.cnGeyao => 6,
        SproutPot.cnJunyao => 10,
        SproutPot.cnTihong => 15,
        SproutPot.cnCloisonne => 20,
      };

  static SproutPot fromSlug(String? raw) {
    final key = (raw ?? '').trim().toLowerCase();
    for (final p in SproutPot.values) {
      if (p.slug == key || p.name.toLowerCase() == key) return p;
    }
    return SproutPot.terracotta;
  }
}

/// 13 枚长期里程碑与主题雅集徽章（轻芽经典 8 枚 + 中国传统花 5 枚）。
enum SproutBadgeKind {
  firstBloom('first_bloom', 'badge_first_bloom.png', '初次破土', '首次收获 1 株满级开花标本', SproutTheme.classic),
  streak7('streak_7', 'badge_streak_7.png', '七日花期', '连续 7 天保持活跃开发节奏', SproutTheme.classic),
  garden30('garden_30', 'badge_garden_30.png', '繁花满园', '温室累计收获 30 株开花标本', SproutTheme.classic),
  forest100('forest_100', 'badge_forest_100.png', '常青之森', '温室累计收获 100 株开花标本', SproutTheme.classic),
  cacheMaster('cache_master', 'badge_cache_master.png', '缓存大师', '单日达成高缓存命中高效协作', SproutTheme.classic),
  multiDevice('multi_device', 'badge_multi_device.png', '多端交响', '单日多台设备接力完成开发', SproutTheme.classic),
  multiAgent('multi_agent', 'badge_multi_agent.png', '百工齐鸣', '单日协同使用 2 种以上工具', SproutTheme.classic),
  recordBreaker('record_breaker', 'badge_record_breaker.png', '破界超频', '开出传说典藏花卉刷新高光日', SproutTheme.classic),
  cnGentlemen('cn_gentlemen', 'badge_cn_gentlemen.png', '岁寒君子风', '集齐朱梅、春兰、秋菊、蜡梅 4 种凌寒清友', SproutTheme.cnTraditional),
  cnYutang('cn_yutang', 'badge_cn_yutang.png', '玉堂春富贵', '集齐迎春、海棠、玉兰、丹桂、牡丹 5 种古典吉花', SproutTheme.cnTraditional),
  cnTopTen('cn_top_ten', 'badge_cn_top_ten.png', '十大名花谱', '集齐中国十大传统名花全套 10 种花卉', SproutTheme.cnTraditional),
  cnTwelveGods('cn_twelve_gods', 'badge_cn_twelve_gods.png', '十二花神令', '集齐康熙十二月花神杯对应 12 种时令名花', SproutTheme.cnTraditional),
  cnFullAlmanac('cn_full_almanac', 'badge_cn_full_almanac.png', '锦绣花朝主', '集齐《中国传统花》全套 20 种主题花卉', SproutTheme.cnTraditional);

  const SproutBadgeKind(
    this.slug,
    this.assetFileName,
    this.labelZh,
    this.conditionZh,
    this.theme,
  );

  final String slug;
  final String assetFileName;
  final String labelZh;
  final String conditionZh;
  final SproutTheme theme;

  static SproutBadgeKind? fromSlug(String? raw) {
    final key = (raw ?? '').trim().toLowerCase();
    for (final b in SproutBadgeKind.values) {
      if (b.slug == key || b.name.toLowerCase() == key) return b;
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
    UsageMetrics? todayMetrics,
    int? scoreOverride,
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

    final safeTokens = todayMetrics != null
        ? (todayMetrics.realUsage < 0 ? 0 : todayMetrics.realUsage)
        : ((todayTokens ?? 0) < 0 ? 0 : (todayTokens ?? 0));
    final safeEvents = todayMetrics != null
        ? (todayMetrics.eventCount > todayEvents
            ? todayMetrics.eventCount
            : (todayEvents < 0 ? 0 : todayEvents))
        : (todayEvents < 0 ? 0 : todayEvents);
    final hasActive = workingCount > 0 || confirmCount > 0 || doneCount > 0;

    final score = scoreOverride != null && scoreOverride >= 0
        ? scoreOverride
        : computeSproutWeightedScore(
            metrics: todayMetrics,
            fallbackTotalTokens: safeTokens,
            fallbackEvents: safeEvents,
            sessionCount: doneCount,
            hasActiveActivity: hasActive,
          );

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
      SproutStage.sprout => 48,
      SproutStage.flourish => 112,
      SproutStage.bloom => 220,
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
      '距离今天绽放还差 ${150 - growth.score} 分，慢慢推进就好。',
    '点进轻芽温室，可以翻看过去开出的每一株标本。',
  ];
  if (pool.isEmpty) {
    return growth.stage.descriptionZh;
  }
  return pool[tapIndex.abs() % pool.length];
}
