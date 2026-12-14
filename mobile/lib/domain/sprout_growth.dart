import 'models.dart';

/// 按等效产出加权计算单日成长分：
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

  final safeTokens =
      (fallbackTotalTokens ?? 0) < 0 ? 0 : (fallbackTotalTokens ?? 0);
  final safeEvents = fallbackEvents < 0 ? 0 : fallbackEvents;
  // 缺少拆分明细时按温和折算系数估算等效产出。
  final raw = safeTokens ~/ 400000 + safeEvents ~/ 2 + safeSessions * 8;
  if (raw > 0) return raw;
  if (safeTokens > 0 ||
      safeEvents > 0 ||
      safeSessions > 0 ||
      hasActiveActivity) {
    return 1;
  }
  return 0;
}

/// 轻芽每日状态小芽成长阶段（按当日活跃产出自动进阶，次日零点自然重置）。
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
        SproutMood.working => '运行协作中',
        SproutMood.confirm => '待你确认',
        SproutMood.done => '刚完成一轮',
      };

  bool get shouldAnimate =>
      this == SproutMood.working || this == SproutMood.confirm;
}

/// 灵动岛与总览状态小芽快照（成长阶段 + 实时情绪 + 下一级进度）。
class SproutGrowthState {
  const SproutGrowthState({
    required this.stage,
    required this.mood,
    required this.score,
    required this.stageProgress,
    required this.todayTokens,
    required this.todayEvents,
  });

  final SproutStage stage;
  final SproutMood mood;

  /// 今日综合活跃分（由当日 Token 消耗、调用轮次与活跃/完成会话加权计算）。
  final int score;

  /// 当前阶段朝下一阶段的进度（0.0..1.0；满级固定为 1.0）。
  final double stageProgress;

  final int todayTokens;
  final int todayEvents;

  bool get isMaxStage => stage == SproutStage.bloom;

  String get displayTitle => stage.labelZh;

  /// 下一阶段提示文案（用于悬停提示与展开面板副标）。
  String get hintText {
    if (mood == SproutMood.offline) return '连接服务后自动记录今日活跃';
    if (mood == SproutMood.confirm) return '有会话等待人工确认，点击查看详情';
    if (isMaxStage) {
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
  }) {
    return SproutGrowthState(
      stage: stage ?? this.stage,
      mood: mood ?? this.mood,
      score: score ?? this.score,
      stageProgress: stageProgress ?? this.stageProgress,
      todayTokens: todayTokens ?? this.todayTokens,
      todayEvents: todayEvents ?? this.todayEvents,
    );
  }

  /// 根据连接状态、当前会话与今日用量推导状态小芽快照。
  factory SproutGrowthState.compute({
    required bool connected,
    required int confirmCount,
    required int workingCount,
    required int doneCount,
    int? todayTokens,
    int todayEvents = 0,
    UsageMetrics? todayMetrics,
    int? scoreOverride,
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
    );
  }

  /// 为灵动岛预览页按目标阶段与会话状态构造演示快照。
  factory SproutGrowthState.preview({
    required SproutStage stage,
    required SessionState sessionState,
    bool connected = true,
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
    );
  }
}
